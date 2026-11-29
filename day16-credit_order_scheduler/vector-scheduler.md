# Work-weighted vector-credit scheduling

`vector_credit_scheduler.sv` lets several traffic classes share an
adapter that owns both transmit descriptors and packet-buffer bytes.
Each class queues requests in arrival order. A buffered head enters the
[vector credit gate](vector-credits.md) only when it can acquire both
resources at the class and port levels. A depleted class retains its
head while a payable class continues if the shared output can accept a
booking.

## Use in an order gateway

Consider two exchange sessions that share a packet FIFO and descriptor
ring. Large single-session order messages can occupy most of the
packet FIFO even while the descriptor ring has room. Give the sessions
separate lanes and set both lane caps. The adapter can still book a
short cancel or session message from a second lane when that request
fits the remaining port resources. A head queued behind a larger
message on the same lane keeps its original order. The classifier must
maintain the exchange session's order and gate dependent messages on a
confirmed venue outcome when necessary. The
[causal order gate](causal-gate.md) provides that separate check.

```mermaid
flowchart LR
    Q0["Session 0 FIFO"]
    Q1["Session 1 FIFO"]
    H["Payable heads<br/>lane and port resources"]
    S["Deficit arbiter<br/>cost + rotating tie break"]
    L["Native vector lease gate"]
    G["Adapter<br/>descriptors and buffers"]
    R["Cumulative adapter releases<br/>slot, run, generation"]
    V["Venue confirmations"]
    C["Causal admission"]
    V --> C
    C --> Q0 & Q1
    Q0 & Q1 --> H --> S --> L --> G
    G --> R --> L
    L -- "Post-release room and slots" --> H
    classDef fifo fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
    classDef select fill:#dcfce7,stroke:#15803d,color:#14532d
    classDef ledger fill:#fef3c7,stroke:#b45309,color:#78350f
    classDef venue fill:#f3e8ff,stroke:#7e22ce,color:#581c87
    class Q0,Q1 fifo
    class H,S select
    class L,G,R ledger
    class C,V venue
```

## Booking policy

1. Each lane has an independent ingress handshake and bounded FIFO.
   Legal requests can arrive on every lane on the same edge. Each
   request has a positive descriptor count and byte count. Requests
   that exceed either static lane or port cap, or arrive in a
   disabled run, complete their ingress handshake with
   `s_rejected[lane]`. A full legal FIFO can accept on the same edge
   as its head books. An incoming entry reaches the head after the
   edge that enqueues it.
2. The ledger exposes credits after any validated cumulative release
   accepted on the current edge. A queued head competes only when its
   entire vector fits and there is a free slot with a remaining
   generation. Stale or malformed releases provide no room. A return
   waiting for the receipt path to become ready has no effect until the
   return handshake. A completed slot can retire and be booked
   again on one edge with a fresh generation.
3. The scheduler charges each head `bytes + DESCRIPTOR_WORK × descriptors`
   units against its lane's deficit. The two physical dimensions keep
   their own independent budgets. A lane's `QUANTA` field specifies
   the work credited per virtual round. Zero selects a one-unit
   quantum. When a payable head already has the required deficit,
   rotation from the last issued lane breaks ties.
4. With no funded payable head, calculate the virtual rounds each
   payable head needs as `ceil((work − deficit) / quantum)` and take
   the minimum. Advance the payable lanes by that many quanta, choose a
   funded head in rotating order, and book it on that edge. This
   computes the first round that can send an order without occupying a
   cycle per empty round. The deficits are unchanged while the grant
   path is held. A resource-constrained lane keeps its balance without
   accruing during the constraint. A lane that becomes empty clears
   its balance.
5. The ledger allocates the two resources when the head leaves its
   FIFO. It holds the grant payload until the adapter accepts it. From
   that transfer, the adapter can return either dimension
   independently using the lease identity. A return can first apply
   on the grant's own transfer edge. A transport release records a
   local buffer or descriptor event. The causal gate receives its
   venue acknowledgment through a separate channel.

## RTL interface

Ports are synchronous to `clk` and use active-high synchronous
`rst`. Each producer holds its valid payload stable until accepted.
Lane-indexed buses pack lane 0 in the least significant field.

| Interface | Signals and contract |
| --- | --- |
| Run identity | `run_identity` is sampled on reset. A zero run disables ingress. Advance to a unique nonzero identity when restarting and fence the adapter before reusing an old identity. Reset discards queued work, pending receipts and all resource ownership. |
| Independent queues | Lane-vector `s_valid/s_ready/s_rejected` and packed `s_descriptors/s_bytes/s_tags/s_payloads`. `s_rejected` qualifies an accepted request that was discarded. |
| Shared grant | `g_valid/g_ready` and `g_slot/g_lane/g_run/g_generation/g_descriptors/g_bytes/g_tag/g_payload`. The wrapper books only eligible requests, so valid grants have `g_status=0` and `g_blocked=0`. |
| Cumulative progress and verdict | `r_valid/r_ready`, the slot/run/generation identity and dimension mask with cumulative counts. `a_valid/a_ready` transfers the status, released deltas and close flag. See the [native return contract](vector-credits.md). |
| Observability | `used_port_*` and `used_lane_*` reflect booked ownership. `queue_depth` and `lane_deficits` expose each queue's current state. `credit_eligible` shows payable heads even while the output is held. Sample `advances` on the booking edge to observe charged virtual rounds. `active_slots` includes held grants and `exhausted_slots` indicates the generation limit. |

Positive `LANES`, `DEPTH`, `SLOTS` and signal widths determine the
geometry. Set `DESCRIPTOR_WORK` to a nonnegative integer and fit each
configured cap and lane quantum in its corresponding parameter field.
Once all native slots exhaust their generations, a coordinated reset
with a fresh run identity is required for further grants. Choose the
generation width for the expected maximum lease reuse between resets.

With a ready grant path, one payable head can book every edge. The
combinational path includes lease return validation, eligibility,
constant quantum arithmetic and both rotating searches. The default
target is a small lane count with shallow queues. Generic synthesis
checks structure. Device-specific clock frequency requires mapping
and place-and-route.

## Checked simulation

![Simulation of class bypass and return-funded booking](vector-scheduler-waveform.svg)

- **18 ns:** Tag `0x10` books lane 0's full 18-byte allocation.
  Two heads remain queued and only lane 1 is payable. The first grant's
  payload stays held until the shared adapter accepts it.
- **26 ns:** An attempted return against the held grant reports
  `STALE_RETURN` (`0x2`). Owned bytes remain 18.
- **42 ns:** The adapter takes tag `0x10` and returns seven bytes on
  the same edge. Lane 0's ten-byte head still cannot fit. Lane 1 books
  tag `0x12` while lane 0 keeps tag `0x11` queued. The port owns 15
  bytes after the refund and the four-byte booking.
- **58 ns:** The final eleven-byte refund and descriptor release
  make the other head payable. Tag `0x11` books on that same edge.
  Its ten bytes and lane 1's four account for the remaining 14 bytes.

Run `make waveform-vector-scheduler` to regenerate the SVG from
`build/vector-scheduler.vcd`. `make test-vector-scheduler` compares
all grant and return fields, FIFO occupancy, credit ownership,
eligibility and deficits against a Python deque model over 11,280
cycles in three geometries. The model advances virtual rounds
individually. The native causality fixture connects the actual
scheduler to the causal gate and checks that a local vector release
leaves the dependent order waiting for a venue acknowledgment.

`make formal-vector-scheduler` checks 11 edges with two lanes, two
entries per lane and two slots. Its assertions check range, safe FIFO
replacement, head ordering under stalls, grant identity and payload,
work conservation, ownership conservation and stable receipts. Covers
reach a multi-round jump, a blocked-lane bypass, accepted duplicate
progress, and reuse of a retiring slot on the same edge.
