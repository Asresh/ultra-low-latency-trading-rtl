# Receiver coverage and ordered repair

[multicast_repair_receiver.sv](multicast_repair_receiver.sv) combines
complete live frames and peer-scoped native repair responses into
one ordered consumer stream. It tracks a bounded sequence window,
scores missing ranges, and paces repeat NACKs. The existing
[repair journal](targeted-repair.md) still owns retention and private
packet retrieval.

## Where it fits

A book receiver can observe live market-data sequence 11 before
sequence 10 reaches its network or DMA queue. It stores 11 and
subsequent in-window packets, requests 10 through its private
repair connection, and releases only the complete next packet.
If the original journal has already evicted 10, the receiver
keeps that hole visible. The application can supply an alternate
qualified live copy or reload from a snapshot and bind a new
subscription cursor.

The [native receive assembler](multicast_receive_assembler.sv) joins
a framed native live port into one atomic record. It checks lane
masks, first/last markers, capacity and identity, and preserves a
native one-record gap. Stamp each input frame with the adapter's
trusted session and journal epoch. The session metadata must be
stable for the frame, including through stalls. Put any required
clock crossings before these RTL interfaces.

```mermaid
flowchart LR
    L["Live feed<br/>packet or native gap"] --> A["Native beat assembler"]
    A --> W["Cyclic coverage window"]
    H["Publisher high-water hint"] --> W
    W --> E["Next exact packet"]
    E --> O["Book or recording sink"]
    W --> G["First missing range"]
    G --> N["Paced private NACK"]
    N --> J["Existing repair journal"]
    J -- "Packet, retention miss or fault" --> W
    C["Receiver session and resume cursor"] --> W
    classDef live fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef window fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef control fill:#fef3c7,stroke:#d97706,color:#422006
    class L,A,O live
    class W,E window
    class H,G,N,J,C control
```

## Admission and coverage

1. Bind an epoch, a strictly increasing nonzero subscriber
   session, and the next expected sequence. The command carries the
   previous current session so a delayed host request cannot replace
   a newer context. A bound session clears the receive window,
   retry state, fault and unavailable indications.
2. Accept complete live and repair records through rotating
   arbitration. A valid frame can own one position in
   `[expected_sequence, expected_sequence + WINDOW)`. Circular
   physical addressing reuses old rows only after that position
   transfers. Frame identity includes its native tag, beat count,
   masks and valid data bytes. Unselected data bytes canonicalize to
   zero. Each packet consists of full nonfinal beats and a nonempty
   final low-lane prefix.
3. An accepted live frame or live gap advances the observed exclusive
   boundary `known_next`. A valid live frame beyond the window can
   demonstrate that boundary even though the packet itself receives
   `AHEAD`. An epoch-matched publisher hint can expose a trailing
   missing range when no subsequent live frame has arrived.
   `gap_first` and `gap_end` show the first contiguous uncovered
   range within the bounded window. The end is exclusive.
4. Select a missing position that has evidence and has reached its
   retry deadline. Selection rotates across the window. A successful
   NACK handshake starts that position's `RETRY_CYCLES` cooldown.
   Other positions can issue during the interval. The NACK uses the
   native peer session and epoch with the low `TAG_W` bits of the
   sequence as its request tag. Connect the peer index at the caller.
   The repair journal's admission receipts remain available to the
   caller. A timed retry can recover from a transient table-full
   result. A held request may still transfer if a live copy fills its
   slot meanwhile.
5. A repair is eligible only for an initiated request with matching
   session, epoch, sequence and tag. A retention miss reports the
   exact native resume position and excludes that row from further
   NACKs. `blocked_head` identifies a miss at the current receive
   cursor. A later valid live record can cover that position.
6. Only the complete exact next packet can present at the consumer.
   Hold its fields until accepted, then advance the sequence by one.
   An exact repeat of a buffered record receives `DUPLICATE`.
   Conflicting buffered bytes set `faulted` and suppress new
   output and NACK offers while an already visible offer may retire.
   Recovery code can establish a fresh session after reconciling
   the receiver with its snapshot.

All transfers occur on the rising edge with valid and ready high.
Control, ingress verdict, NACK and consumer offers each hold their
fields independently. A bind reports busy while a packet or NACK
offer is visible, so replacing a context cannot retract a held
transaction. Status values for bind are applied (`0`), invalid
session (`1`) and busy (`2`). The receiver and native journal use
the all-ones sequence as the terminal next-cursor sentinel. An
unavailable or faulted head never advances itself.

## Records and verdicts

The live and consumer frame word packs packet tag, beat count, the
vector of keep masks, and the vector of data from high to low.
Beat zero occupies the low slice of each vector. The repair input
takes the [native repair result](targeted-repair.md) unchanged,
including its applicability signal. The receive verdict gives
status, whether this came from the repair input, sequence and
resume.

| Status | Meaning |
| --- | --- |
| 0 `BUFFERED` | Accepted an original or repaired packet into its slot. |
| 1 `DUPLICATE` | The buffered packet exactly matches this canonical record. |
| 2 `OLD` | The cursor already delivered or moved past that sequence. |
| 3 `AHEAD` | The sequence is beyond the bounded coverage window. |
| 4 `STALE` | Session, epoch or repair applicability differs from the current receiver. |
| 5 `BAD_RECORD` | The record is malformed. |
| 6 `CONFLICT` | The same buffered sequence carries different canonical bytes or metadata. |
| 7 `LOST` | The native journal reports retention loss for a requested position. |
| 8 `BACKEND_FAULT` | The native repair path reports failure. The position remains eligible for paced retry. |
| 9 `UNSOLICITED` | No corresponding request or the request tag differs. |
| 10 `GAP_EVIDENCE` | A native live gap contributes a new possible receive boundary. |

Choose positive `WINDOW`, `MAX_BEATS` and `DATA_BYTES`, with
`WINDOW <= 2**SEQUENCE_W`. Storage scales with the number of
frames in the window. At most one input record can transfer on
each edge. Generic synthesis checks structure. Device timing
requires placement and routing.

## Checked native waveforms

![The retained frame fills a receive hole and delivers before newer live packets](docs/receiver-waveform.svg)

- **66 ns.** The live assembler's sequence 11 establishes a gap
  beginning at 10. The receiver transfers its private request for
  10 at **74 ns**.
- **102 ns.** The native repair transfers the full two-beat
  packet. The gap clears. The checked packet appears on the
  output at **106 ns** and holds until **122 ns**. Later live
  packets follow in order at **130 ns** and **138 ns**.

![An evicted head stays blocked until a new session explicitly rebinds](docs/receiver-rebind.svg)

The later live frame at **186 ns** demonstrates the missing range
`[13, 17)`. The journal's earliest retained sequence is 15.
The request for sequence 13 reports a native miss at **282 ns**.
The receive cursor stays at 13 until a snapshot rebind installs
session 8 at sequence 17 at **430 ns**. After native live replay,
that frame transfers at **458 ns**.

Run `make test-receiver lint-receiver synth-receiver formal-receiver
waveform-receiver`. Three window and retry geometries compare
11,010 cycles to an independent dictionary model, including
out-of-order frames, invalid shapes, session changes and held
outputs. The linked fixture uses the actual journal and private
repair port. The 14-edge bounded harness checks window ownership,
exact progression, fault and miss behavior, and stability of held
channels. The two SVGs come from `build/receiver-native.vcd`.
