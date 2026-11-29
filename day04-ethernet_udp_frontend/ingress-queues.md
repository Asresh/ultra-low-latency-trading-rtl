# Class-queued routed receive

`eth_queued_routed_frontend` splits the native, validated UDP receive stream into independent application lanes. Each class has a bounded packet store and a separate metadata and payload ready/valid interface. A class can receive freely, reject all new arrivals, or enforce both a packet and payload-byte budget. A frame becomes visible to the application after the final beat is copied and checked.

A trading FPGA can send order acknowledgements to a continuously serviced low-latency lane and send bulk reference or recording traffic to a slower host-facing lane. When the bulk buffer fills, the FPGA drains and counts further bulk frames while the acknowledgement lane keeps accepting eligible work. A separate metered lane can bound bursts into a recovery or telemetry processor. All classes still share the native MAC and validated ingress copier.

```mermaid
flowchart LR
    MAC["Shared MAC input"] --> V["Native route and UDP validation"]
    V --> C["Rule-selected class<br/>and complete frame metadata"]
    C --> A["Class limit and packet/byte meter"]
    A -->|"Reserve and copy"| P0["Bulk packet FIFO"]
    A -->|"Reserve and copy"| P1["Response packet FIFO"]
    A -->|"Drain whole frame"| D["Disposition and counters"]
    P0 --> B["Bulk application lane"]
    P1 --> F["Response application lane"]
    P0 --> D
    P1 --> D
    classDef wire fill:#cffafe,stroke:#0891b2,color:#164e63
    classDef policy fill:#ede9fe,stroke:#7c3aed,color:#3b0764
    classDef bulk fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef priority fill:#dcfce7,stroke:#15803d,color:#14532d
    class MAC,V wire
    class C,A,D policy
    class P0,B bulk
    class P1,F priority
```

## Frame and lane contract

Build the new top with [rtl.f](rtl.f) and [rtl_ingress.f](rtl_ingress.f). The MAC, routed TX, ARP, and classifier control ports follow the [routed endpoint](routed-udp.md). The receive outputs are packed by class. Class 0 occupies the low element. The native queue field in the 384-bit metadata selects a class. The native metadata format, including rule epoch and receive timestamp, carries through unchanged.

Each lane emits metadata first. A zero-byte datagram retires on that handshake. A nonempty datagram retains its FIFO slot while the associated body transfers, including any sink stalls. The packet store uses synchronous reads and a held output beat. It can fetch the next word when the sink accepts the current word. Body output holds while ready is low, with contiguous low-lane keep and zero in inactive lanes. Each class retires FIFO order. Different classes can retire independently.

At the native metadata edge, the stage accepts or discards the frame using the current policy, queue occupancy and declared UDP payload length. A full class sheds its incoming frame even if its current head will retire on that same edge. If the frame has a body, the copier consumes all its source beats through last. A reserved frame publishes only after the declared byte count, first, last and keep agree. A copy shape failure leaves the partial slot inaccessible. The original MAC front end verifies actual frame shape, headers and checksum before the copy starts.

Every frame yields an `admission_event` pulse with original metadata and the class policy generation sampled on entry. A body event occurs after its source last transfers. The policy monitor observes those pulses in the same clock domain. Statistics provide coherent aggregate evidence when a monitor does not collect every pulse.

| `admission_result` | Meaning |
| ---: | --- |
| 0 | A complete packet entered its class FIFO. |
| 1 | The native parser or classifier already rejected the frame. See the native code in `admission_info`. |
| 2 | The native classifier index has no physical class. |
| 3 | Declared UDP payload exceeds the packet store. |
| 4 | The class is closed or lacks packet or byte credit. |
| 5 | The selected class was full at the metadata edge. |
| 6 | A reserved frame's body failed the copy shape checks. |

Evaluation follows the table order for rejections 1 through 5. The late shape check is used only after a reservation. Native rejects and unmapped classes report generation zero. Each valid class configuration advances its own modulo-16-bit generation. A configuration during body replay applies to later metadata. The frame already owned by the copier keeps its earlier disposition and generation.

## Meter and accounting

An `admission_cfg_valid && admission_cfg_ready` transfer takes priority over a simultaneous new metadata offer, including a rejected configuration. It can still run during body copy. Mode 0 is bypass, mode 1 is closed, and mode 2 is metered. Set all capacity and refill fields to zero in bypass and closed modes. Metered mode requires positive packet capacity and each refill within its capacity. A valid configuration initializes both budgets to capacity. Invalid requests pulse `admission_cfg_error` and preserve the preceding configuration.

Supply `meter_tick` at the desired timebase. A tick adds the configured refills up to each capacity. Eligibility uses balances observed before the metadata edge. If a frame already qualifies on a refill edge, the balances refill to capacity and then subtract that frame's charge. Admission charges one packet and the declared UDP payload bytes. Zero-byte UDP still costs one packet. A later copy failure retains its charge. Drops due to policy, full queues, native checks, or oversize consume no tokens.

Pulse `class_snapshot` to freeze one coherent pre-edge image and advance the saturating snapshot ID. Read `class_stat_data` with `class_index` and `class_stat_index`. Counters saturate. Occupancy counts committed packets, and offered packets can include a frame still copying.

| Index | Snapshot quantity |
| ---: | --- |
| 0–1 | Valid classified offers and packets published |
| 2–5 | Policy, full, oversize and copy drops |
| 6 | Delivered packets |
| 7–8 | Published and delivered UDP payload bytes |
| 9–10 | Current and peak committed occupancy |
| 11–13 | Packet tokens, byte tokens and active mode |
| 14–15 | Global native rejections and unmapped classes |

## Checked native traces

![Bulk fullness and class 1 progress in the native simulation](ingress-classes-waveform.svg)

IPv4 IDs 10 and 11 fill the bulk queue at 605 ns and 965 ns. ID 12 is drained and reports full at 1,405 ns. Class 1 queues ID 13 at 1,825 ns and transfers its body while the bulk consumer remains blocked.

![Packet and byte limits in the native receive simulation](ingress-meter-waveform.svg)

ID 14 reports insufficient byte budget at 2,195 ns. Zero-length ID 15 uses the remaining packet credit and publishes at 2,505 ns. ID 16 then reports a policy drop. A refill at 2,855 ns makes ID 17 eligible, and it publishes at 3,185 ns. A separate later frame closes its class's policy mid-copy. Its disposition retains the old generation, and the next datagram uses the new closed policy.

`make test-ingress` runs the routed integration and Python wire audit for 15 dispositions, six egress metadata records, 12 exact body beats, and two coherent snapshots. The fixture uses real VLAN, IPv4 option and UDP checksum bytes. The independent cycle oracle checks 15,000 edges across one, three and five classes, including all seven dispositions, 187 aborted body copies, 1,983 accepted body beats and 1,344 snapshot edges. `make formal-ingress` checks held interface ownership, packet-count conservation, credit bounds and atomic disposition over 12 clocks with two depth-one classes. `make lint-ingress synth-ingress` checks the new top. The three-class native fixture geometry synthesized to 103,109 generic cells with zero structural findings. `make waveform-ingress` regenerates both tracked SVGs from the checked fixture.
