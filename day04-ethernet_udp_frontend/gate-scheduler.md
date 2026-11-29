# Scheduled Ethernet transmit windows

The [gate scheduler](eth_gate_scheduler.sv) shares one native 64-bit
MAC transmit stream between two preframed lanes. A recurring schedule
defines when each lane can start a packet and how much time must
remain in its window. It reuses the project's packet-locked arbiter
and retains the selected lane through downstream stalls and inter-beat
gaps.

A feed replay rack can put urgent exchange packets on lane 0 and a
bulk reference stream on lane 1. A guard interval for the bulk lane
can keep it from launching near a reserved urgent window. Set the
guard to the largest permitted MAC-beat count for that lane at one
beat per clock. A separate MAC that stalls mid-packet or inserts
additional idle edges can still delay service. The scheduler records
that overrun, and lets the admitted packet finish intact.

```mermaid
flowchart LR
    U["Urgent native lane"] --> A["Packet-locked<br/>burst arbiter"]
    B["Bulk native lane"] --> A
    C["Atomic schedule"] --> P["Periodic phase + guard checks"]
    P -->|"Candidate eligibility"| A
    A --> M["MAC client stream"]
    A --> O["Packet, overrun and blocked-offer counts"]
    classDef inout fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef schedule fill:#dcfce7,stroke:#15803d,color:#14532d
    classDef mux fill:#ffedd5,stroke:#c2410c,color:#431407
    class U,B,M inout
    class C,P schedule
    class A,O mux
```

## Interface

Each lane uses the same 74-bit packing as the shared MAC arbitration
point in the [routed link](eth_routed_link.sv). Bits 63:0 hold data,
71:64 hold byte keep, and bits 72 and 73 indicate the last and first
beats. The offered lane holds valid and its complete beat while ready
is low. Pair this module with two independent native TX clients.
Each client is responsible for frame construction and length. The
original routed link keeps its existing default arbitration.

A configuration contains a positive period and both lane windows in
one transfer. Lane 0 occupies the low field in each packed vector.
An open interval is inclusive at its start and exclusive at its
end. A nonempty interval requires a nonzero guard no larger than its
length. Equal endpoints with guard zero close the lane. A successful
transfer installs the complete schedule, resets the phase to zero,
and advances the modulo epoch. The phase advances on each MAC clock
and returns to zero after the last phase in the period. Reset opens
both lanes without a deadline.

The first visible beat locks the packet even if the MAC has yet to
accept it. A pending configuration waits through that ownership
period. When the MAC is idle, configuration has priority over a new
packet, including a malformed configuration. Invalid transfers pulse
`cfg_error` and preserve the current schedule and its clock. If both
lanes qualify, lane 0 gets priority up to the configured burst
limit. The arbiter then selects lane 1 for its next eligible packet.

At the final handshake, `overrun` pulses for the sending lane if
the original window has already closed. That original deadline
remains in force even if the period rolls over while the packet
is stalled. The per-lane `sent_count` and `overrun_count` fields
are modulo 32-bit counters. `blocked_offer_cycles` counts idle
arbitration edges on which an offered lane is ineligible. It
excludes time behind an owned packet and edges used for configuration.
The counters and windows are in the MAC clock domain.

## Verification

![A stalled urgent Ethernet packet retains MAC ownership after its gate closes](gate-waveform.svg)

The initial schedule commits at 35 ns. Lane 0 opens at 45 ns, and
its first beat transfers at 55 ns. The MAC stalls from 90 to 210 ns
across the 165 ns close. The final beat at 245 ns raises the late
pulse and releases ownership. The configuration offered at 70 ns
can now transfer, and its invalid guard raises the error at 255 ns.

`make test-gate` runs three geometries against a Python oracle that
uses absolute deadlines and compares exact MAC beats encoded as
VLAN-tagged Ethernet IPv4 UDP frames. The 11,700 cycle checks include
8,006 transferred beats, overlapping and closed windows, held
configurations, malformed guards, epoch wraps and both overrun
lanes. `make formal-gate` checks 16 edges in a reduced geometry and
covers late completion and delayed eligibility. `make waveform-gate`
regenerates the checked trace. `make synth-gate` checks the default
generic structure.
