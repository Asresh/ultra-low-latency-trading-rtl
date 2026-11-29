# CQ completion notification broker

`dma_banked_cq_notify` observes the [banked DMA core](banked_dma.md) and emits MSI-style messages with a bank, interrupt vector, queue incarnation and cursor range. It uses the native committed completion tail and the native head after an actual host release. A request that the queue rejects changes neither cursor. Notification transport and ordinary CQ ownership run independently.

An FPGA gateway can configure a low batch threshold for time-sensitive order-control completions and an adaptive threshold for a bulk recording queue. If the host polls the recording queue and drains several records at once, adaptive mode can batch subsequent wakeups at that observed service size. A deadline still wakes a host when traffic slows below the threshold. Full-CQ pressure can request a wakeup even if the new suffix is smaller than the batch threshold.

```mermaid
flowchart LR
    A["Successful AXI CQ B"] --> T["Native CQ tail"]
    H["Accepted release doorbell"] --> R["Native CQ head"]
    T --> W["Subtract released and advertised prefixes"]
    R --> W
    R --> M["Train bounded adaptive batch"]
    C["Native configuration acknowledgement"] --> E["Queue incarnation"]
    W --> S["Batch, oldest age or full CQ"]
    M --> S
    E --> S
    S --> Q["Round robin and held notification"]
    Q --> P["Host interrupt adapter"]
    P --> D["Read current cursors and archive CQ"]
    D --> H
    classDef hw fill:#cffafe,stroke:#0891b2,color:#164e63
    classDef ctl fill:#ede9fe,stroke:#7c3aed,color:#3b0764
    classDef sw fill:#dcfce7,stroke:#15803d,color:#14532d
    class A,T,R hw
    class C,E,W,M,S,Q ctl
    class H,P,D sw
```

## Wiring and policy

Connect `native_enabled`, `native_head` and `native_tail` directly to the corresponding same-clock banked observations. Feed the original configuration request handshake, requested bank, and its acknowledgment and success bits to the tap. That interface serializes native configuration responses. A successful reconfiguration starts a new epoch for the selected bank, including replacement at the same addresses and seed. The tap flags the in-progress bank as `configuring` from request acceptance through its response. The broker pauses cursor interpretation and new report capture for that bank during the transaction. Peer banks continue normally.

`note_cfg_valid && note_cfg_ready` changes one bank's notification policy. `note_cfg_error` pulses on an invalid transfer. The chosen vector is a 16-bit value for the platform adapter. The default policy is off. Legacy interrupt levels and moderation remain available on the DMA core.

| Mode | Batch selection | Delay |
| ---: | --- | --- |
| 0, off | Set both thresholds to zero. | Set delay to zero. |
| 1, fixed | Set the minimum and maximum to the same positive value no larger than the ring depth. | A positive delay enables a timer. Zero disables it. |
| 2, adaptive | Set an ordered positive minimum and maximum within ring depth. The initial target is the minimum. A nonzero native head advance sets the next target to the released count, clamped to that interval. | The timer uses the same rules as fixed mode. |

The packet source is the unreturned part of `[CQ head, CQ tail)` for which no report has been allocated. Capturing a report into the held register claims that interval through its sampled tail. It incurs no synthetic release or bank accounting change. When the host releases entries before a report capture, the broker drops those entries from candidacy. An already registered message still transfers unchanged. A partial release leaves a suffix, and the age is recomputed from the oldest surviving eligible position. Each resident slot has its own saturating age, measured in observing clocks. Time at a configuring bank is paused until its acknowledgment.

## Message and recovery contract

The output is a ready/valid interface. Arbitration rotates after each capture. A held message occupies the shared output register until ready, and other banks can accumulate new candidates meanwhile. The reported fields are sampled at capture.

| Field | Meaning |
| --- | --- |
| `note_bank`, `note_epoch`, `note_vector` | Bank, native configuration epoch and programmed adapter vector. |
| `note_head`, `note_first`, `note_tail` | Observed released head, first eligible absolute slot, and exclusive committed tail. All three wrap modulo 32 bits. |
| `note_count`, `note_unreturned` | Newly claimed slots and total outstanding slots in the observed window. |
| `note_age`, `note_threshold` | Saturating age of the first eligible slot and the batch target used for this report. |
| `note_reason` | Bit 0 batch, bit 1 timeout, bit 2 full CQ. Multiple reasons may coincide. |

Treat a message as a wakeup and read live coherent cursors before consuming or releasing CQ entries. Match its bank and epoch against the current configuration and observe the native configuration boundary before using it to select a ring. The [restart journal](queue_checkpoint.md) provides a separate durable completion boundary. An accepted notification alone provides no host credit. The adapter handles its actual PCIe MSI or MSI-X transport and host ordering.

The broker accepts one native retirement per bank per clock and a release no larger than the previously committed window. An impossible observation latches that bank's `cursor_fault` and stops its new reports until a new native epoch. A native configuration is expected to expose an empty CQ. An epoch increment that would wrap raises `epoch_exhausted` and fences new reports for that bank until reset. An old held notification carries its original epoch and remains stable across either condition. A coordinated reset clears broker epochs, configuration, and held work. The external adapter owns the boot namespace across resets.

## Checked native traces

![A banked CQ stays invisible while B is held and its report keeps the old epoch through reconfiguration](completion-batch-waveform.svg)

Bank 0's completion bytes reach simulated memory while B is held. Its committed tail first advances at 595 ns. The second retirement advances the tail at 855 ns and the batch report becomes valid at 865 ns. The third retirement wraps the native tail to zero, and an accepted release returns all three credits at 1,235 ns. The target changes from two to three at 1,245 ns. Native reconfiguration starts epoch 2 at 1,605 ns while the stalled report retains epoch 1. A peer candidate that the host had already released never enqueues.

![A timeout targets the surviving completion across cursor rollover](completion-timeout-waveform.svg)

Bank 1 commits two positions at 1,925 ns and 2,205 ns. The host advances the head at 2,225 ns and releases the older one. The surviving position at `0xffffffff` reaches the 55-clock setting, and its report claims the single position ending at wrapped tail zero at 2,775 ns.

`make test-notifications` exercises actual banked RTL and compares all output pins against an independent concrete-record oracle for 15,000 clocks across one, three and five banks. It observes 2,451 report transfers, 3,989 held cycles, 23 tail wraps, and fault, saturation and incarnation transitions. `make formal-notifications` checks 16 clocks on a reduced two-bank, depth-two broker, including held-message stability, exact report intervals and fail-closed cursor and epoch behavior. Generic synthesis of the default standalone tap and broker reports 12,388 cells with zero structural findings. `make waveform-notifications` regenerates both traces from native simulation.
