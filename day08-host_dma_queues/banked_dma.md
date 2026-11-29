# Banked duplex DMA

`banked_host_dma` runs a native descriptor worker per logical queue. Each bank owns its SQ and CQ cursors, capture channel, packet staging area, and interrupt state. The workers share one 64-bit AXI4 port through separately arbitrated read and write directions. A packet arbiter joins their PULL streams and keeps one packet's identity from its first offered beat through its final transfer.

A trading FPGA can assign a verified PUSH telemetry capture to one queue, scheduler control READBACK and FENCE requests to another, and user packet replay to a third. A software capture consumer can stall the PUSH offer while the replay sink keeps a complete PULL blocked. The control queue can still read memory and retire its descriptors. A congestion event on the physical memory bus still affects every queue that needs the busy direction.

```mermaid
flowchart LR
    HOST["Host SQ/CQ doorbells"] --> CTRL["Bank config and<br/>address isolation"]
    CTRL --> A["Bank 0<br/>capture worker"]
    CTRL --> B["Bank 1<br/>packet worker"]
    CTRL --> C["Bank 2<br/>control worker"]
    A --> R["AR/R arbitration"]
    B --> R
    C --> R
    A --> W["AW/W/B arbitration"]
    B --> W
    C --> W
    R <--> MEM["Shared AXI memory"]
    W <--> MEM
    B --> P["Packet-locked output"]
    C --> P
    P --> TX["FPGA packet sink"]
    A <--> RX["Independent capture lanes"]
    classDef host fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef bank fill:#ede9fe,stroke:#7c3aed,color:#32165d
    classDef rd fill:#cffafe,stroke:#0891b2,color:#083344
    classDef wr fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef stream fill:#dcfce7,stroke:#16a34a,color:#14532d
    class HOST,CTRL,MEM host
    class A,B,C bank
    class R rd
    class W wr
    class P,TX,RX stream
```

## Native records and control

The [banked top](banked_host_dma.sv) uses the same 32-byte SQ and CQ ABI, queue-local modulo-32-bit cursors, and descriptor rules as the [original top](README.md). In the completion image, the queue field identifies the global bank number. Capture and interrupt signals arrive in packed per-bank arrays. Bank 0 occupies the low-order element. The shared packet stream uses `packet_bank` with the same global numbering. Within one bank, completions follow submission order. The global order can vary under contention.

The configuration ingress serializes global region claims, then lets the selected native worker validate its local layout and empty-ring rules. A claim covers its SQ ring, CQ ring and payload aperture. Every pair of enabled banks must be disjoint. Half-open boundaries allow adjacent ranges. Failed configuration preserves the old claim and queue. Disabling an empty bank releases its claim. Invalid bank IDs and stopped banks return failed control acknowledgments. `cfg_ack` and `host_ack` are sampled pulses with their associated success bits. The addressed worker's ordinary doorbell checks still enforce SQ space and CQ credit. Another bank can process a doorbell while a configuration transaction waits on its peer.

Each bank's completion tail, SQ head, and IRQ state advance only after the corresponding CQ write has received its successful B response. This preserves the [host journal's](queue_checkpoint.md) recovery boundary on every bank. Give each configured bank its own externally managed incarnation and journal. Reconcile its native cursor window and exact ring bytes. One bank's observed timestamp or cursor provides no completion evidence for a different bank.

## Ownership and faults

| Resource | Ownership starts | Ownership ends |
| --- | --- | --- |
| AXI read | First visible AR offer. The accepted address establishes the expected R beat count. | Accepted RLAST at the count implied by ARLEN. |
| AXI write | First visible AW offer. W is routed only after address transfer. | After accepted WLAST, the corresponding B response transfers. |
| PULL output | First visible packet beat, including a stalled first beat. | Accepted packet last. |
| PUSH input | A bank-specific capture offer transfers. | The bank accepts the final beat or raises its own capture abort. |

Read and write owners are independent. Each shared arbiter rotates after a completed transaction, and a continuously offered lane can see at most `BANKS-1` other successful selections before service. This is a bound in completed transactions. The duration of an outstanding transfer depends on its peer. The physical AXI port uses one ID-zero read burst and one ID-zero write burst. W beats stay associated with their original AW, and all R and B responses qualify exactly one bank. A held completion B can block other CQ writebacks while reads continue. A held PULL frame can block peer PULL output while peer memory-only work continues.

A malformed RLAST or an unsolicited R response quarantines the read direction until a coordinated reset. An unsolicited or premature B response quarantines the write direction. The other direction keeps its current ownership. A well-framed unsuccessful B belongs to one worker. If it was that worker's CQ write, the worker stops without publishing either cursor, while peers can keep using that physical direction. A capture timeout or malformed frame affects its bank's own stream and completion. The device integrator coordinates reset with the memory adapter when protocol framing is lost. The core and journal can expose pending work and committed rows to that recovery process.

## Checked RTL traces

![Independent queues retire while PUSH capture and PULL output wait](banked_isolation_waveform.svg)

Bank 0 offers capture at 345 ns. Bank 1 starts holding a packet at 705 ns. Bank 2's READBACK and FENCE retire at 735 and 1,025 ns even though both streams are waiting. Bank 0 accepts its capture at 1,045 ns and subsequently retires its verified PUSH and FENCE. The sink becomes ready at 1,890 ns, and the arbiter gives bank 2 the stream only after bank 1's final beat.

![Bank 2 reads through the bank 0 completion response stall](banked_duplex_waveform.svg)

The memory model holds B from 2,150 to 2,690 ns. During the hold, bank 2 fetches its next descriptor and transfers three payload read beats. The two CQ tails stay at their prior positions. Bank 0's tail advances to zero at 2,715 ns, after its write response transfers. Bank 2 retires its own completion at 2,795 ns.

`make test-banked` checks two-, three- and five-bank RTL runs, including exact payload bytes, held first-beat ownership, ring rollover, overlap rejection, region handoff, capture abort isolation, failed CQ writes and malformed bus responses. The host auditor reopens independent journal files across 50 actual binary RTL snapshots and compares 23 completion identities and 83 packet bytes. The fabric oracle checks all visible AXI control and routing pins for 16,800 seeded cycles across one, two, three and five banks. These include 2,107 duplex cycles, 5,078 accepted R beats and 4,487 accepted W beats, with deliberate protocol injection and reset recovery.

`make formal-banked` checks exclusive response routing, held address and payload ownership, and sticky quarantine over 18 clocks in a three-bank fabric. It also checks transaction dispatch and nonoverlapping region claims over nine clocks with two banks and 12-bit addresses. `make lint-banked synth-banked` checks the top, including a one-bank lint profile. Default three-bank generic synthesis produces 141,021 cells with zero structural findings. `make waveform-banked` regenerates both SVGs from the checked three-bank example.
