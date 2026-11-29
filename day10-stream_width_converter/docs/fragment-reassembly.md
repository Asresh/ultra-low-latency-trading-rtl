# Offset-addressed fragment reassembly

`fragment_lane_reassembler.sv` stitches fragments from independent
physical lanes into ordered packet streams. A fragment names its
logical flow, run and packet sequence, carries the entire packet
length, and supplies consecutive bytes at a declared offset. Gaps can
remain in one packet while other flows continue.

## Where it fits

A capture FPGA can distribute packet segments across several internal
receive queues. A scheduling pause or uneven DMA descriptor service can
bring a later segment back first. Carry the packet identity and original
byte offset through each queue, then use this stage to reconstruct the
packet before feeding a narrower capture or validation pipeline. If the
segments include a raw FCS, the [FCS/edit companion](fcs.md) can verify
the assembled original packet and regenerate the checksum after edit.

The [shared channel pool](channel-pool.md) arbitrates already framed
packet streams. This stage accepts sub-packet segments that can arrive
in any order and from different lanes. All physical lanes use the same
clock. Place a clock-crossing buffer ahead of any lane arriving from a
separate clock domain.

```mermaid
flowchart LR
    L0["Physical lane 0<br/>fragment, offset, identity"]
    L1["Physical lane 1<br/>fragment, offset, identity"]
    A["Round-robin ingress<br/>independent per-lane verdict"]
    W0["Flow 0 reserved context window"]
    W1["Flow 1 reserved context window"]
    H["Choose a complete next sequence"]
    O["Frame-atomic width conversion"]
    E["Native FCS checker or packet sink"]
    C["Authorized head skip"]
    L0 & L1 --> A
    A --> W0 & W1
    C --> W0 & W1
    W0 & W1 --> H --> O --> E
    classDef lane fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef verify fill:#fef3c7,stroke:#d97706,color:#422006
    classDef store fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef out fill:#ede9fe,stroke:#7c3aed,color:#321437
    class L0,L1 lane
    class A,C verify
    class W0,W1 store
    class H,O,E out
```

## Admission and delivery

1. Reset chooses the common `run_identity` and sets every logical
   flow to `START_SEQUENCE`. For each flow, the next expected sequence
   and the next `WINDOW-1` values may own a context. Contexts are
   dedicated to that logical flow. Circular slot addressing lets
   the next sequence advance without moving queued payloads.
2. A physical lane presents the flow, run, sequence, overall packet
   size, byte offset, keep and data. Each transfer carries one
   fragment, with a nonempty low-lane keep prefix. Its bytes may
   start at any packet offset within `0 .. total-1`. Dirty unused
   lanes are ignored. The total must match any existing context.
3. A disjoint fragment writes its range and marks those byte
   positions as present. A fragment whose bytes are already
   present and identical is acknowledged without a write. Partial
   overlap or a conflicting byte rejects the whole fragment, so
   previously accepted bytes and gaps stay intact.
4. The received-byte bitmap and count commit a packet only when all
   positions are covered. A complete packet waits for earlier
   sequences in its flow. Round-robin output chooses between flows
   with complete heads and retains the entire selected frame over
   sink backpressure. A final output transfer advances that flow.
5. An explicit head skip names the exact flow, active run, and next
   sequence. It can advance past a missing sequence or clear an
   incomplete context, returning how many bytes it discarded. A
   complete head is protected from a skip even while stalled. A
   successful skip prevents same-flow fragment admission for that
   edge. Unrelated lanes remain eligible.

The sequence counter stops at its maximum and the flow becomes
exhausted after emitting or skipping that last identity. Coordinate
a new nonzero run with the fragment producers before reusing
sequences. Reset clears in-progress and completed contexts and all
held verdicts.

## Ports and verdicts

All channels transfer on rising edges when valid and ready are high.
The producer holds valid payload across a stall. Packed fields place
lane or flow zero in the least significant field. Use positive
widths and capacities, `MAX_FRAME <= 65535`, and
`1 <= WINDOW <= 2**SEQ_W`.

| Channel | Signals and contract |
| --- | --- |
| Physical ingress | `s_valid/s_ready` and packed `s_flows/s_runs/s_sequences/s_totals/s_offsets/s_keeps/s_data`. One eligible physical lane is selected per cycle. |
| Physical verdicts | `report_valid/report_ready` and packed `report_status/report_flows/report_runs/report_sequences/report_covered`. Each lane has an independent receipt, so a held receipt does not consume another lane's opportunity. |
| Head skip | `drop_valid/drop_ready/drop_flow/drop_run/drop_sequence` and `d_valid/d_ready/d_status/d_flow/d_run/d_sequence/d_discarded`. |
| Output | `m_valid/m_ready/m_data/m_keep/m_first/m_last/m_flow/m_run/m_sequence/m_length`. Lane zero is the first byte of each output beat. Unused lanes are zero. |
| Observability | `expected_sequences` and `exhausted_flows` are per flow. `occupied_contexts` and `complete_contexts` expose the circular context bits. |

| Fragment status | Meaning |
| --- | --- |
| 0 `ADDED` | New bytes written, packet still incomplete. |
| 1 `COMPLETE` | New bytes written, packet fully covered. |
| 2 `DUPLICATE` | Requested range already held exactly these bytes. |
| 3 `BAD_FLOW` | Unknown logical flow. |
| 4 `BAD_SHAPE` | Non-prefix keep, zero/oversize packet, or bytes outside its length. |
| 5 `STALE` | Wrong run, disabled run, exhausted flow, or retired sequence. |
| 6 `TOO_FAR` | Sequence is ahead of the bounded receive window. |
| 7 `WRONG_TOTAL` | Packet size disagrees with its existing context. |
| 8 `OVERLAP` | Conflicting or partially covered range. No bytes are written. |

Successful writes and duplicates report the resulting covered-byte
count. Rejections report zero. Skip status is `0` applied, `1` unknown
flow, `2` stale identity and `3` complete head.

## Checked waveform

![Cross-lane fragments reassemble under an independent flow stall](fragment-waveform.svg)

- **14 ns.** Flow 0's sequence 1 completes while sequence 0 is
  missing. The next beat adds bytes from a different physical lane
  to sequence 0. The younger completion stays queued.
- **22–86 ns.** Flow 1's sequence 0 holds the output while the sink
  stalls. Flow 0 rejects a conflicting overlap at **26 ns** and
  recognizes an identical range at **30 ns**. Flow 0's sequence 0
  completes at **62 ns**, and begins output when flow 1 retires
  at **86 ns**.
- **106 ns.** The last three-byte slice of flow 0 sequence 0
  transfers and exposes sequence 1. Sequence 1 transfers at
  **110 ns**, after the older packet's bytes.
- **154 ns.** An exact skip clears flow 0 sequence 2 with one
  covered byte. Sequence 3 is already complete and transfers
  at **158 ns**. A late fragment for sequence 2 receives
  `STALE` at **166 ns**.

Run `make fragment-test fragment-lint fragment-synth fragment-formal
fragment-waveform` from Day 10. Three seeded geometries compare
11,445 cycles to a sparse byte-map oracle. The native FCS cascade
reassembles a valid frame and a corrupted frame, checks the newly
edited bytes and trailer, and confirms that the corrupted frame
produces only a verdict. The bounded formal harness checks context
and byte ownership, sequence windows, write exclusion, and stable
data and receipts across stalls. The SVG is rendered from the bench
capture `build/fragment-bond.vcd`.

The stage accepts at most one fragment per clock and emits one beat
per clock when a complete ordered head is available and the sink
accepts it. Byte coverage and storage scale with
`FLOWS × WINDOW × MAX_FRAME`. Generic synthesis checks structure.
Device timing and memory mapping require a target implementation.
