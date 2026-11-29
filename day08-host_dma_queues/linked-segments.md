# Linked host DMA segments

The ordinary [native scatter/gather worker](scatter_gather.md) reads a
contiguous table. Enable `ENABLE_LINKED_SEGMENTS` on `host_dma_queues`,
`banked_host_dma` or `banked_host_dma_axil` to add node-based
GATHER, SCATTER and DIGEST. A linked descriptor can describe a packet whose
buffers and metadata come from different preallocated pools in the same
queue aperture. The preflight walker resolves and saves every segment
before any packet or payload transfer. It uses the same worker, AXI
transport, and completion publication as the native table instructions.

A market-data replay process can compose a transport header, a separately
owned instrument block and a trailer without copying them into one host
buffer or finding contiguous metadata space. The capture path can use the
same layout to write a header and body to separate log buffers, with
optional readback verification before the host accepts CQ completion.
Ownership generation helps a producer detect accidental reuse of a node
from an older pool reservation.

```mermaid
flowchart LR
    SQ["32-byte native SQ record"] --> A["Read one bounded metadata node"]
    A --> B["Validate pointer, generation, ordinal and payload range"]
    B -->|More nodes| A
    B -->|Complete disjoint plan| C["Native gather, scatter or digest"]
    B -->|Rejection| W["32-byte native CQ write"]
    C --> W
    W --> D["Commit SQ head and CQ tail after B"]
    style SQ fill:#dbeafe,stroke:#2563eb,color:#172554
    style A fill:#dbeafe,stroke:#2563eb,color:#172554
    style B fill:#fef3c7,stroke:#d97706,color:#78350f
    style C fill:#dcfce7,stroke:#16a34a,color:#14532d
    style W fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style D fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
```

## SQ, node, and CQ formats

The linked opcodes are GATHER (8), SCATTER (9), and DIGEST (10).
The native SQ address field points to the first 32-byte linked node.
The length field is the logical payload bytes over all nodes. In the
high 32 bits of the final SQ word, bits [31:8] carry a nonzero 24-bit
generation and bits [7:0] carry the exact positive node count. The count
must fit the configured `MAX_SEGMENTS` (default eight, up to 255 for the
linked mode). Native flags, identity, and expected CRC stay in the
existing fields. Optional readback verification applies to SCATTER.

| Node byte offset | Little-endian field |
| ---: | --- |
| 0 | Next node address, u64, zero only on the last node |
| 8 | Payload segment address, u64 |
| 16 | Positive payload byte length, u32 |
| 20 | Owner generation, u32, high eight bits zero |
| 24 | Zero-based ordinal, u32 |
| 28 | Reserved u32, zero |

Both addresses use the existing payload aperture and eight-byte
alignment. The first node must be nonzero. Node intervals are exactly
32 bytes, can straddle pages and must be disjoint. Payload intervals
use rounded AXI footprints and cannot intersect any metadata node or
other payload interval. Nonfinal lengths are multiples of eight.
The last may end in a partial beat. Total bytes must equal the SQ length
and fit the worker's packet buffer.

Publish the descriptor, nodes, and source bytes before the doorbell.
Keep ownership of all referenced storage with the queue until completion
or coordinated queue reset. Set one generation for every node in the
same allocation lifetime and avoid reusing it while older nodes may
still be encountered. The generation is an explicit software value.
The usual host/FPGA memory-coherency and aperture controls apply.

## Preflight and retirement

Before each metadata read, validate its complete footprint against the
aperture and previously claimed metadata and payload ranges. Repeated
pointers, too-small residual aperture, and metadata discovered inside
an earlier payload range therefore stop before issuing that read.
After receiving a node, validate its ordinal, reserved fields, terminal
pointer, generation, payload footprint and aggregate bytes. No capture,
packet offer or payload command occurs until the whole node plan is
valid. The validated segment addresses and lengths remain pinned
inside the worker through transfer and optional readback. Both payload
directions preserve logical node order even when physical addresses are
out of order.

The worker writes one native completion per completed descriptor.
A successful gather publishes after the packet's final transfer; a
successful scatter has accepted all payload write responses and, if
requested, verified a fresh readback digest. The same aggregate CRC
rules apply across nodes. AXI payload responses can leave earlier
writes visible on error. The worker publishes SQ head, CQ tail and
optional notification after the CQ B handshake.

| Code | Linked failure disposition |
| ---: | --- |
| 2 | Invalid SQ flags, count or zero generation |
| 3 | Invalid logical length, head alignment, head address or head footprint |
| 4 | Metadata or payload read response error |
| 10 | Invalid segment range, overlap, alignment or aggregate length |
| 11 | Repeated, overlapping, misaligned or out-of-aperture metadata pointer, wrong ordinal, bad terminal link or malformed node fields |
| 12 | Node generation differs from the descriptor generation |

Errors carry the original descriptor identity and zero successful bytes.
A malformed RLAST remains a native transport protocol failure. It
stops that worker and does not commit SQ or CQ. Synchronous reset
abandons the plan. Apply the existing coordinated memory-fabric reset
contract when resetting with external traffic outstanding.

## Reproduce the native traces

![Linked metadata fetches precede all payload fetches](linked-preflight-waveform.svg)

The first node splits into AR requests at `0x0ff8` and `0x1000`.
The second node at `0x1800` transfers before the payload starts at
`0x2ff8`. The first complete packet offer follows at 1565 ns.

![Bank 1 completes while the linked gather waits for packet ready and memory B](linked-commit-waveform.svg)

Bank 1's independent fence commits at 1895 ns while bank 0's gather
remains held. Bank 0's payload last transfers at 1995 ns. Its
completion response transfers at 2195 ns and the queue cursors publish
on the following rising edge.

`make test-linked` runs 62 linked native submissions through the actual
AXI-Lite, banked workers, and shared memory fabric. The independent
[byte-range oracle](dma_linked.py) predicts the exact AXI command
addresses, result identity and payload bytes across successes, stale
or cyclic metadata, media faults, fail-stop recovery, and cursor
rollover. The checked waveform comes from those same simulation pins.
Use `make waveform-linked` to rebuild both figures.
`make formal-linked` checks bounded metadata admission, stalled read
command stability, and success-only publication with two plan entries
and a bounded 12-bit aperture.
`make lint-linked synth-linked` checks the enabled composition and plan.
