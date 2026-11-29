# AXI-Lite control plane

`banked_host_dma_axil` attaches a 32-bit AXI4-Lite slave to the existing
[banked DMA workers](banked_dma.md) and [CQ broker](completion_notifications.md).
Queue memory still moves through the separate 64-bit AXI4 burst master. The
control slave, burst master, DMA streams and broker share `clk` and synchronous,
active-high `reset`. The adapter also exposes the native legacy IRQ levels and the
broker's ready/valid notification stream for platform-specific interrupt routing.

```mermaid
flowchart LR
    Host["Host MMIO"] --> Port["AXI-Lite<br/>independent AW, W and AR"]
    Port --> Shadow["Per-bank staging<br/>configuration, cursors, policy"]
    Shadow --> Worker["Banked DMA<br/>region validation and ring credits"]
    Shadow --> Broker["CQ notification policy"]
    Worker <--> AXI["Shared AXI memory master"]
    Worker -- "Committed CQ cursors" --> Broker
    Worker --> Snapshot["Pinned status and counters"]
    Broker --> Snapshot
    Snapshot -- "MMIO read response" --> Port
    Broker --> Notify["Notification sink"]
    style Port fill:#dbeafe,stroke:#2563eb,color:#172554
    style Shadow fill:#e0e7ff,stroke:#4338ca,color:#1e1b4b
    style Worker fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style Broker fill:#fef3c7,stroke:#d97706,color:#78350f
    style Snapshot fill:#f3e8ff,stroke:#7e22ce,color:#3b0764
```

A trading-server driver can allocate a low-latency command queue and a separate
packet-capture queue in host memory, map one register page for each bank, and
configure their completion batching independently. A monitor can take a pinned
snapshot to diagnose whether a capture is waiting for a DMA write response or
whether published completions are waiting for the host to return CQ credit.
The MMIO boundary assumes an upstream PCIe or SoC bridge and interrupt routing.

## Register ABI

Addresses are 17-bit byte offsets. Bank `i` occupies `0x100 * i` through
`0x100 * i + 0xFF`; indexes from 0 through `BANKS-1` map. The top supports
1–256 banks, ring depth `2**RING_LOG` with `RING_LOG` from 1–8, and notification
age and epoch widths from 1–32. All registers are naturally aligned little-endian
32-bit words. The endpoint uses the same register permissions for all
`AWPROT` and `ARPROT` encodings.

| Global address | Access | Meaning |
| --- | --- | --- |
| `0x10000` | R | Hardware ID `0x444D4138` |
| `0x10004` | R | Bank count [8:0], ring log [15:12], age width [23:16], epoch width [31:24] |

| Bank offset | Access | Meaning |
| --- | --- | --- |
| `0x00 / 0x04` | RW | SQ base low/high |
| `0x08 / 0x0C` | RW | CQ base low/high |
| `0x10 / 0x14` | RW | Payload window low bound low/high |
| `0x18 / 0x1C` | RW | Payload window exclusive high bound low/high |
| `0x20` | RW | 32-bit configuration seed for all ring cursors |
| `0x24` | RW | Native IRQ batch [7:0] |
| `0x28` | RW | Native IRQ delay in clocks |
| `0x2C` | W | Apply native configuration with data 1 to enable or 0 to disable |
| `0x30 / 0x34` | RW | Staged SQ tail producer cursor / CQ head returned cursor |
| `0x38` | W | Publish both staged cursors with the current bank generation as data |
| `0x3C` | RW | Broker mode [1:0] and notification vector [31:16] |
| `0x40 / 0x44` | RW | Broker minimum / maximum threshold, each `RING_LOG+1` bits |
| `0x48` | RW | Broker delay in clocks, `AGE_W` bits |
| `0x4C` | W | Apply broker policy with data 1 |
| `0x50` | W | Capture status snapshot with data 1 |
| `0x54` | R | Live native configuration generation |
| `0x58 / 0x5C` | R | Snapshot generation / flags |
| `0x60 / 0x64` | R | Snapshot SQ head / tail |
| `0x68 / 0x6C` | R | Snapshot CQ head / tail |
| `0x70` | R | Snapshot broker epoch, zero extended |
| `0x74 / 0x78` | R | Snapshot completed / rejected counters |
| `0x7C / 0x80` | R | Snapshot cycle counter low/high |
| `0x84 / 0x88` | R | Snapshot pull bytes low/high |
| `0x8C / 0x90` | R | Snapshot push bytes low/high |
| `0x94` | R | Snapshot valid in bit 0 |
| `0x98` | W | Pulse native IRQ acknowledgement using current bank generation as data |

Snapshot flags are enabled [0], busy [1], fatal code [3:2], global read/write
quarantine [4]/[5], broker epoch exhaustion [6], broker cursor fault [7],
legacy IRQ backlog [15:8], and IRQ level [16]. Reserved bits read as zero.

Each strobe merges the corresponding byte lane of a staging write. Reserved
bits must be zero after merging. A zero-strobe staging write succeeds without
modifying state. Every command requires all four strobes. The slave returns
`DECERR` for unmapped or misaligned addresses and `SLVERR` for access-direction
or command validation errors, reserved-bit writes, or native/broker rejection.
Error reads return zero. Reads of staging fields show the proposed values,
including fields left staged after a rejected commit.

## Ordering and driver use

1. Assign one software owner to each bank's staged transactions. Write the
   desired configuration, then apply it through `0x2C` and wait for the MMIO
   write response. Native validation still enforces ring geometry, nonoverlap,
   and disabled or empty-bank rules. Failed apply operations preserve the old
   native configuration.
2. Read the generation from `0x54`. Each successful enable, reconfigure or
   disable advances that 32-bit value once and initializes both staged cursors
   from the accepted seed. Independent banks advance independently. At the
   maximum generation the adapter refuses further configuration until reset.
3. Publish initialized descriptors to host-visible DMA memory before writing
   the staged tail and ringing the doorbell. Use the host platform's DMA/cache
   synchronization and MMIO ordering mechanisms. The doorbell checks the
   selected bank's generation and sends the tail and head together to native
   credit validation. Return CQ credit only after reading or archiving the
   corresponding completions.
4. For broker mode 0 set minimum, maximum and delay to zero. Fixed mode 1
   requires a nonzero equal minimum and maximum within ring depth. Adaptive
   mode 2 permits an ordered inclusive threshold range within ring depth. A
   zero delay disables the timer. Apply the policy at `0x4C`, then consume
   notification records via the broker handshake. The record's epoch identifies
   the bank lifetime in which it was issued, including when a report is held
   through a later configuration change.
5. Capture a snapshot through `0x50` and wait for its response before reading
   the bank's snapshot words. Each command samples status, cursors and counters
   from one pre-edge state. A subsequent capture on the same bank overwrites
   that bank's image. Coordinate competing readers that also capture snapshots.
   A successful native reconfiguration keeps the prior snapshot readable with
   its captured generation. Reset invalidates and clears every image.

The slave holds one write transaction. AW may precede W, W may precede AW, or
both may transfer together. The first half is held until the other arrives.
Each accepted pair executes once and the next write starts after the response
transfers. Native commands report completion after their actual acknowledgement.
The broker's policy error is sampled one cycle after its request transfers. B
and R data are stable while held. The AR channel remains available during a
blocked write response, and a read concurrent with a state update samples the
old state. Reset cancels held channel halves and responses, clears the adapter,
and also resets the native engines and broker. Generation values are local to
that hardware reset interval; the host must rediscover the queue state after a
device reset.

## Checked traces

![Write data arrives before address; stale generation is rejected before the native doorbell](axil-doorbell-waveform.svg)

The first W-before-AW transaction gets `SLVERR` for the stale generation and
leaves the native SQ tail at `0xffffffff`. The next uses the current generation
and advances that tail to zero. The native handshake is a single pulse even
while the MMIO B response waits.

![CQ commit reaches the notification broker while an earlier snapshot read is held](axil-snapshot-waveform.svg)

The first read at the old CQ tail is stalled through the memory B handshake,
native CQ rollover, and broker notification. Its R word stays `0xffffffff`
while a snapshot command on the independent write channel freezes the updated
tail. The next read returns zero.

`make test-axil` runs the real three-bank fixture and a deterministic independent
Python byte-array oracle with over 1,600 MMIO operations. The native fixture
checks bank-overlap rejection, retry, revision fencing, notification policy,
wraparound and rejected CQ over-release, snapshot pinning and reset cancellation.
`make formal-axil` checks the adapter for 13 clocks with two banks, arbitrary
channel ordering and stalls, response pinning, native command handoff,
generation update and isolation, and per-bank coherent snapshot updates.
`make lint-axil synth-axil` verifies the composited top, and
`make waveform-axil` regenerates the checked VCD and both figures.
