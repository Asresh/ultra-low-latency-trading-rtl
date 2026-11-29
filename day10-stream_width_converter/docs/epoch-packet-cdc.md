# Packet ownership across independent clock resets

[`epoch_packet_gearbox`](../epoch_packet_gearbox.sv) validates and
converts a source frame with the existing packet gearbox. The converted
frame occupies an immutable packet RAM slot before its ownership crosses
a descriptor FIFO. The destination returns the slot only after its
final ready/valid transfer. An independent flush request on either
endpoint cancels both endpoints' pending ownership. An acknowledged epoch
notice fences the next session.

In a market-data lab, a capture DMA can replay complete packets on its
clock while a parser runs on an independent clock. Resetting just the
parser's path can leave an older frame partially consumed. The link-down
indication lets its assembler discard those bytes. An explicit epoch
notice separates newly accepted replay traffic from that canceled frame,
even if the DMA reuses the same packet tag.

```mermaid
flowchart LR
    subgraph S["Source clock"]
        I["Native framing and width conversion"]
        L["Packet slot ownership"]
        M["Monotonic generation owner"]
    end
    subgraph D["Destination clock"]
        E["Acknowledged epoch notice"]
        P["Held converted packet"]
    end
    I --> R["Dual-clock packet RAM"]
    I --> L
    M --> F["Descriptor FIFO"]
    L -->|Complete packet metadata| F
    F --> E
    F --> P
    R --> P
    E --> A["Return FIFO"]
    P -->|Accepted final word| A
    A --> L
    A --> M
    style I fill:#dbeafe,stroke:#2563eb,color:#172554
    style R fill:#f3e8ff,stroke:#7e22ce,color:#4c1d95
    style L fill:#fef3c7,stroke:#d97706,color:#78350f
    style F fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style A fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style E fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style P fill:#dcfce7,stroke:#16a34a,color:#14532d
```

## Source and destination interfaces

`source_clk` owns `s_*`, source status and native `report_*`.
`dest_clk` owns `m_*`, destination status and the epoch notice.
Lane zero carries the earliest byte. The source framing path requires
full nonfinal masks, a contiguous nonempty final mask, and an invariant
16-bit tag within each frame. A failed packet gets its native source
diagnostic and owns no crossing slot. Source reports identify validation
and can transfer before the payload reaches the destination. They are
therefore distinct from final destination acknowledgments.

The source writes every converted beat into the selected slot.
Publication sends slot, generation, tag and exact converted beat count
only when the slot's final word has been written. The destination
accepts a current-generation descriptor, starts its own RAM read and
offers one held output beat. The destination reads another word only
when the prior nonfinal word transfers. `m_first`, `m_last` and
`m_epoch` identify packet and generation boundaries. All fields hold
through downstream backpressure while the link is up.

The source can fill other slots while the destination stalls. The
default has four crossing slots with up to 128 bytes each, plus the
native source packet buffers. `source_free_slots` reports physical
slot ownership in the source domain. A full ring stalls new slot
capture until an exact credit returns. Descriptor and credit FIFOs
carry small control words, while the dual-clock RAM carries payload.
The two sides never read and write the same leased slot simultaneously.

## Independent flushes and generation fence

`source_flush` and `dest_flush` are asynchronous active-high requests.
Either asserts the data-plane reset to both sides, with independently
synchronized release in each clock domain. Pending framing, packet
slots, descriptors, credits and diagnostics are abandoned.
`source_up` and `dest_up` drop even when one local clock is paused.
A source must discard a partly accepted packet and any outstanding
validation report at a flush. A destination that already accepted
part of a packet must discard its open assembly when link-down is
observed. Earlier transfers are historical and cannot be undone.

`power_reset` additionally clears the generation owner. Soft flushes
leave its state intact. Once both reset synchronizers and FIFO links
can progress, the source publishes a fresh nonzero generation marker.
The destination holds `dest_epoch_valid` and `dest_epoch` until its
consumer transfers the notice. The acknowledgment crosses back before
`source_up` permits another input frame. No new destination frame can
appear before its notice is accepted. A flush can cancel a published
marker before acknowledgment. Its generation remains consumed and
recovery publishes a later marker. Keep the generation namespace
separate across hard power reset.

The current maximum representable generation can carry packets. A
subsequent flush blocks the link and sets `epoch_exhausted`. It cannot
reuse the old generation before hard reset. Each side checks the expected
type and epoch of its received descriptors or credits. A mismatch or
an invalid ownership return sets that side's fault flag and stops its
local transfers until coordinated flush. Clocked progress requires
both clocks to run and the destination to accept its epoch notice.

Use implementation-specific constraints for the clock crossings,
the Gray bus paths and dual-port RAM. This build checks asynchronous
handshakes in digital simulation and generic synthesis. Physical
CDC behavior and timing need target-specific validation.

## Checked traces

![Packet slot credit follows the final destination ready/valid transfer](epoch-credit.svg)

During egress backpressure both packet slots remain owned. The
destination accepts the first packet's last beat at 2359 ns.
Its return credit crosses to the source and frees the slot at 2397 ns.

![A destination-only flush fences a new packet generation](epoch-fence.svg)

A destination-only pulse at 9480 ns cancels the partially emitted
frame and a queued descriptor. The next notice offers epoch 2 at
9569 ns. Source admission resumes at 9687 ns after the destination's
acknowledgment crosses back. The next marked packet uses the same
tag with different checked bytes.

![A source flush stops an offer while the destination clock is paused](epoch-stopped-peer.svg)

The source flush asserts at 10668 ns while the destination clock
is stopped. Both links stay down even after the pulse is released.
After the clock restarts, the destination receives epoch 3 and
accepts its notice. Source admission resumes at 10965 ns.

Run `make epoch-test epoch-lint epoch-synth epoch-formal epoch-waveform`.
The independent Python model derives source diagnostics, ordered bytes
and egress masks for 225 frames across 3→5, 7→3 and 1→2 widths and three
asynchronous clock ratios. The native bench verifies publication before
first presentation, returned credit after last transfer, independent
backpressure, local flushes with partial inputs and outputs, a stopped
peer, epoch exhaustion, hard reset recovery and a canceled epoch
notice. The 18-clock formal ledger proof checks ownership updates,
terminal capture, and invalid credit rejection. Waveforms are generated
from `build/epoch/cdc.vcd`. Use
[`rtl_epoch.f`](../rtl_epoch.f) for the optional top.
