# Lease-backed physical frame transport

The [transport array](vector_frame_transport_array.sv) adds a private read, capture and transmit stage to each physical route. It accepts a booked lease, reads the associated packet by its opaque pointer, checks exact byte length and ownership before offering payload, then releases descriptors and buffer bytes on separate native credit operations. The [round-robin return mux](vector_frame_return_mux.sv) locks each shared native return until the corresponding acknowledgement routes back to its originating physical adapter.

A hardware gateway can use this when a staged order points to an encoded packet in adapter-owned memory. The read descriptor can return to its pool when the entire packet has arrived and passed validation. Captured bytes remain charged until the downstream MAC or transport sink accepts the final byte. Another session can use the recycled descriptor while the first packet remains held on one stalled route. The return says whether local memory is available. Venue acknowledgements use the separate [causal order gate](causal-gate.md).

```mermaid
flowchart LR
    L["Native booked lease and payload pointer"] --> Q["Per-route reader command"]
    Q --> B["Tagged reader beats"]
    B --> C["Private exact-length capture"]
    C -->|"Complete and validated"| M["Held physical frame"]
    C -. "Reader finished" .-> R["Owned cumulative credit return"]
    M -. "Terminal sink transfer" .-> R
    R --> V["Shared native ledger or failover stage"]
    V --> R
    U["Malformed frame or fetch timeout"] --> O["Local outcome"]
    V --> O
    classDef credit fill:#fef3c7,stroke:#b45309,color:#451a03
    classDef ingress fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef wire fill:#dcfce7,stroke:#15803d,color:#052e16
    class L,R,V credit
    class Q,B,C ingress
    class M,U,O wire
```

## Wiring and packet validation

Packed vectors place physical path zero in the least significant slice. Connect the failover stage's `m_valid/m_ready` and packed lease records to the array's `s_*` interface. Map the existing lease payload to `s_pointers`. Connect the array's `r_*` and `a_*` directly to the native failover return and receipt interface, with matching slot, run, generation, epoch, tag and credit widths. One shared native return can be in flight. A delayed credit acknowledgement does not remove an already held physical packet or stop capture on other paths. Any wrong-path acknowledgement selects the recorded origin and reports a credit fault there.

The array sends the exact lease identity, expected byte count and pointer on `q_*`. A reader can return its first beat on the request transfer edge. Older or unsolicited beats are drained and counted. A beat with the exact active slot, run, lease generation and route epoch is eligible for capture. Use little-endian byte positions, starting at lane zero. Valid bytes must occupy a contiguous low prefix. Every beat except the last uses every lane. Exactly one last beat must coincide with the booked length. The array clears invalid output lanes and holds data, mask, last and tag unchanged through downstream stalls.

A reader error, invalid keep, early or missing last, or length overrun discards private data. After the reader command is accepted, `IDLE_LIMIT` consecutive clocks without an owned beat cause a timeout. Unrelated beats cannot extend the timeout. A held reader command waits for its handshake, and a held output waits for the sink. A new booking cannot reuse that path while the previous transaction or its outcome remains outstanding. The default allocates one 128-byte capture per physical path with eight lanes per beat. Set geometry and byte width so the intended packet capacity can be represented by the lease.

## Credit and fault visibility

A complete valid capture permits an exact descriptor-only refund. The last output transfer enables the exact byte refund. If both events precede a new return offer, one request can report both. A rejected packet can return the entire owned vector after discarding the private capture. A return remains stable under a stall even if the packet completes while it is held.

The adapter checks the complete return identity, native accepted status, the expected deltas, and whether the ledger closed the lease. It never sends a second cumulative request after inconsistent native evidence. An already-visible packet continues to its terminal handshake while the path is fenced. Coordinate reset with native credit state, reader state, and the actual transport before reopening a path. Other paths retain their own stage and fence state.

| Local outcome | Meaning |
| ---: | --- |
| 0 | Output reached its terminal sink handshake and both native resources were reconciled. |
| 1 | The supplied lease token was structurally unusable. No unowned return was attempted. |
| 2 | Owned packet exceeds configured private memory. |
| 3 | Keep mask is empty, sparse, or partial on a nonfinal beat. |
| 4 | Length overrun, early last, or missing last on the expected final beat. |
| 5 | Reader returned an owned failure. |
| 6 | Owned fetch progress timed out. |
| 7 | Native return evidence disagrees with the outstanding request. The path is fenced. |

The held outcome reports the original tag, accepted capture bytes and actual output bytes. This separates pre-transmit rejection from a disagreement observed after a local send.

## Measured waveform and reproduction

![The native descriptor refund precedes both held output beats and the final byte refund](vector-frame-waveform.svg)

At 125 ns a complete six-byte packet is first offered. Descriptor ownership returns at 145 ns while all six bytes remain reserved. The first output beat transfers at 195 ns. The second waits and transfers at 245 ns. The native byte return frees the capture at 265 ns, followed by the stable local outcome.

```sh
make test-frame
make FRAME_SEED=17377 FRAME_GROUPS=147 test-frame
make lint-frame synth-frame formal-frame frame-waveform
```

A [native credit link fixture](tb_vector_frame_link.sv) connects the array to the actual vector ledger. Three different byte widths compare independent packet expectations, old reader identities, both credit milestones, malformed packets, timeout and wrong native receipt. The last case injects a route-epoch mismatch after the native descriptor refund and verifies exact output plus a retained byte lease. A separate scoreboard checks persistent return ownership at one, three and five paths with independent sink stalls and deliberate wrong-path replies. The bounded tests check the frame protocol through 16 clocks and the return mux through 12 clocks. The default generic two-path array synthesizes to 7,697 cells. Physical Fmax and mapped storage remain unmeasured. [Packet oracle](vector_frame_vectors.py) · [Return oracle](frame_return_mux_vectors.py) · [Formal tasks](vector_frame.sby)
