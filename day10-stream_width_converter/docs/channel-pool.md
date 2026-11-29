# Shared frame pool with guaranteed per-flow capacity

A capture card can receive bursts from multiple feed decoders that share
one downstream DMA stream. One decoder might see a large replay batch
while another receives a small live packet. The shared frame pool keeps
per-flow ordering, admits each flow against its own quota, and converts
complete packets to the output width. It can borrow unused common slots
without consuming another flow's guaranteed capacity.
[channel_packet_pool.sv](../channel_packet_pool.sv)

```mermaid
flowchart LR
    A["Market-data lane"] --> S["One-beat round robin"]
    B["Replay lane"] --> S
    C["Diagnostic lane"] --> S
    Q["Per-flow reservations and limits"] --> S
    S --> V["Independent frame assembly and verdicts"]
    V --> R["Shared frame byte store"]
    R --> F["Ordered queue per flow"]
    F --> O["Frame-atomic output arbitration"]
    O --> D["Native width-converted packet stream"]
    V --> X["Independent per-flow verdict mailboxes"]
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef ledger fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef result fill:#fef3c7,stroke:#d97706,color:#451a03
    class A,B,C source
    class Q,S,V,R,F ledger
    class O,D,X result
```

## Ingress framing and arbitration

Each source owns one slice of the ingress bus. Flow zero occupies the
least significant slice. Present its data, byte keep mask, first and
last markers, and 16-bit tag while asserting its bit in `s_valid`.
Keep those fields constant until its `s_ready` bit is high on a rising
edge. Only one source transfers per edge. Round robin advances after
each accepted beat, so several sources can have frames open concurrently.
A blocked flow's offer stays held while the arbiter serves other eligible
sources.

Byte lane zero carries the first byte. The input uses a full mask on a
nonfinal beat, and a nonempty low-lane prefix on a final beat. Assert
first on the first beat only, and carry the same tag through the packet.
All selected bytes of a legal packet transfer in their original order.
An incomplete frame never reaches the output. A successful final
beat appends a descriptor to that flow's output queue.

The output supplies the original tag and flow identity throughout the
packet. There are explicit first and last markers, and unused data lanes
are zero. Round robin advances only after the final beat transfers. Once
offered, the frame owns the shared output until its final transfer,
including during a stall. With a ready sink and flows continuously
queued, each flow gets one frame per round. A stalled shared sink
backpressures all output flows.

## Ownership and configuration

Each flow owns the storage slot for any active healthy capture and all of
its complete queued frames. The configuration sets a guaranteed number
of slots and a total occupied-slot limit for that flow. Frame addresses
are drawn dynamically from the same global free pool. The default
guarantees one slot per flow when the pool can hold them all. Otherwise
default guarantees are zero. The initial per-flow limit is the full pool.

For each edge, count how many of every flow's guaranteed slots are still
unused. A new frame under its guarantee has guaranteed admission while
its verdict mailbox is available and the arbiter selects it. A frame
above its guarantee can borrow only when the pool has strictly more
free slots than the sum of all unused guarantees. This preserves
capacity for an inactive flow whose first packet arrives during a burst.
The per-flow limit applies to guaranteed and borrowed slots together.
Quota affects new valid frames. An admitted frame can complete without
another allocation.

A configuration transfer sets one flow's guarantee and limit using
`cfg_valid && cfg_ready`. The stable ordered receipt echoes the flow and
effective values. Both occupancy and capacity safety are checked against
pre-edge state. An accepted change takes priority over new healthy
allocations on that edge, while active captures can progress. A slot
retired on an edge becomes available to new frames on a later edge.

| Configuration status | Meaning |
| ---: | --- |
| 0 | Applied |
| 1 | Flow index outside the configured geometry |
| 2 | Limit exceeds pool size or guarantee exceeds limit |
| 3 | Existing occupancy is higher than the requested limit |
| 4 | The sum of guarantees exceeds the pool, or existing borrowed occupancy leaves too little free capacity to satisfy the new guarantees |

A zero limit disables healthy allocations for that flow. A host can drain
existing traffic before lowering a busy limit. Independent verdicts can
stall without changing stored frames or blocking another flow's receipts.

## Malformed frames and abort

Every flow reserves a verdict mailbox when its first beat transfers.
The transfer of an illegal orphan beat also reserves that mailbox. When
any beat makes a healthy frame invalid, the hardware releases its slot
on that edge and discards subsequent bytes through the real last marker.
A malformed frame's first beat needs no slot when its fault is already
visible. Discarded bytes still contribute to the reported selected-byte
count, which saturates at 65,535. The first failure wins. Within a beat,
mask validity precedes first-marker, tag, and length checks.

| Verdict | Meaning |
| ---: | --- |
| 0 | Complete frame queued |
| 1 | Keep mask violates byte-lane framing |
| 2 | Tag changed inside a frame |
| 3 | Observed length exceeds the per-slot capacity |
| 4 | Missing first marker or unexpected first marker inside a packet |
| 5 | A source explicitly abandoned an otherwise healthy incomplete frame |

When a producer or its adapter detects an abandoned partial packet, it
can transfer its flow's `abort_valid && abort_ready`. Abort applies only
to an open capture or discard sequence, outranks that flow's input on
the same edge, and closes the reserved verdict. For a frame already
being discarded, the first fault remains the verdict. The producer
drops the abandoned tail after an accepted abort and begins its next
packet with a fresh first marker. The other ingress flows can still
transfer while an abort is accepted.

This contract keeps one abandoned frame or a stalled receipt local to
its original flow. Reset abandons all open and complete frames, pending
verdicts and quota updates. The producer and consumer drop partial
transfers at the same reset boundary. Use positive flow and slot counts
and byte widths and per-frame capacity within 1–65,535. The generic
byte-store implementation verifies structure. Larger pools benefit from
a RAM mapping suited to the output width, read latency, and target FPGA.

## Checked waveforms

![Held first packet preserves guaranteed capacity for two other flows](pool-waveform.svg)

Flow 0 reaches three owned slots at 26 ns. Its next pending frame must
wait because two free slots are reserved for the other flows. Flows 1
and 2 enter their slots at 34 and 38 ns despite flow 0's held input.
The sink makes progress at 82 ns. The first packet completes at 86 ns,
then flows 1 and 2 transfer at 90 and 94 ns before flow 0 can continue
sending its queued frames.

![A tag fault releases storage before the discarded frame ends](pool-recovery.svg)

Flow 2's tag fault releases its slot at 122 ns, when flow 1 also retires
a healthy packet. A second flow-1 packet transfers at 134 ns. Flow 2
receives its final beat at 142 ns and reports the original tag fault.
The explicit abort at 194 ns clears a different capture that never
received its final beat.

Run `make pool-test` for four geometries, including a single-slot
configuration and more flows than slots. The seeded oracle uses
independent byte lists and logical FIFO queues to compare 23,054 exact
samples, 1,853 output frames, 4,960 output beats, and 3,649 verdicts.
One test checks saturation after a malformed frame exceeds 65,535
selected bytes without occupying a slot. A native cascade widens
the pool's output through the original packet block and checks that two
healthy frames survive while a malformed frame and explicit abort remain
local. `make pool-formal` runs a 12-edge bounded check for storage and quota
conservation, frame locking and stable output and control responses.
Run `make pool-waveform` to regenerate both figures.
