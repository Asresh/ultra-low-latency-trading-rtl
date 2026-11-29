# Graceful OUCH session drain

The [drain controller](ouch_session_drain.sv) fences ordinary commands,
resolves pending venue work and requests full cancellation of each
remaining live chain. It queues a native SoupBinTCP logout after the
live and pending counts reach zero. This gives a gateway operator a
repeatable procedure for taking down an order route before a planned
network migration or session restart.

```mermaid
flowchart LR
    H["Operator drain request"] --> F["Fence host commands"]
    V["Venue ack, fill and cancellation events"] --> L["Native order ledger"]
    F --> L
    L --> C["Scan slots and queue full cancels"]
    C --> L
    L -->|"Zero live and pending"| O["Emit native Soup logout"]
    O --> R["Observe registered fault state and checkpoint"]
    R --> S["Held drain result"]
    classDef ctl fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef state fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef out fill:#dcfce7,stroke:#15803d,color:#14532d
    class H,F,V ctl
    class L,C state
    class O,R,S out
```

## Hardware wiring and operating contract

Use the wrapper and the native session in the same clock domain. Route
the host command and logout ports through the wrapper, and give it the
native slot query port. Route normal session notices to their existing
consumer and tap their valid and content into the wrapper. Venue RX, TX,
login, and the transport shutdown indication keep their native paths.
The wrapper accepts a drain alongside neither an offered host command
nor an offered host logout. Once it accepts a drain, hold the upstream
route closed if the host intends to stop trading after the result.

Pending entry, replace and cancel requests keep their venue semantics.
The controller scans for live slots without pending commands and uses
the current order reference in a native full cancel with zero remaining
quantity. A venue event can win the race between a slot query and cancel
validation. The native gateway then revalidates the command against the
new slot state and can report a harmless local rejection. A slot with a
successful native cancel enqueue is attempted once per drain. A venue
reject or partial cancellation can leave residual exposure and require
operator reconciliation or a new drain attempt. The count named
`result_sent` measures local native cancel enqueues. Venue acceptance
and terminal lifecycle events arrive on the ordinary notice stream.

A zero tick limit gives an unbounded operation. A positive limit is
checked while scanning for additional work and while waiting for the
final logout beat. A cancel or logout already offered to the native
endpoint remains offered until acceptance or transport failure. The
scan checks elapsed time after that native transaction settles. A stalled
notice consumer or serializer can therefore extend a drain beyond the
configured tick limit. Keep notice and TCP sinks serviced, and use the
outer transport policy when a hard wall-clock deadline is required.
An already queued logout can still transfer after an unconfirmed report.

Once the native serializer accepts a logout request, its next final TX
beat is the complete three-byte Soup logout. Connect
`core_tx_last_accepted` to the actual native TX valid, ready and last
handshake. The wrapper checks the registered sequence and fault state
one edge later. That captures a sequenced peer event committed on the
same edge as the final TX beat, and reports a fault if native RX
reported one. An immediate adapter disconnect after the accepted beat
does not undo that local transmission. Outcome 0 records the local
handoff to TCP and the native checkpoint. Venue receipt is evidenced
separately by the adapter and exchange.

| Status | Meaning |
| ---: | --- |
| 0 | Logout's final beat transferred and the native state reports no fault or remaining exposure. |
| 1 | A drain started while the session was unavailable, replaying, or closing. |
| 2 | Transport or the usable native session was lost before logout transfer. |
| 3 | The tick limit elapsed with unresolved work. |
| 4 | Logout was queued and its final beat was still unconfirmed at the limit. |
| 5 | The final beat transferred, but the registered native state showed a fault or unresolved exposure. |

The report carries the operator tag, enqueue count, sampled live and
pending counts, and native next sequence. Failure receipts that precede
logout transfer capture pre-edge native state. Keep the ordinary audit
stream for exact lifecycle and venue evidence. Results hold until
accepted, and ordinary host control remains fenced while a result is
waiting.

## Verification

![The session waits for venue clearance and the accepted logout before completing the drain](drain-waveform.svg)

The eight-slot native trace enters drain at 2,825 ns. The controller
queues one cancel at 2,845 ns. After the other entry is acknowledged,
its cancel queues at 3,495 ns. The peer's final cancellation clears
live and pending counts at 3,965 ns. The serialized logout waits for
TCP ready until 4,125 ns. The drain receipt appears at 4,135 ns using
the registered post-transfer state, and then holds while its sink stalls.

`make test-drain` checks 48 exact native TX packets, 78 notices and
63 state barriers across two-, five- and eight-slot geometries. The native
fixtures cover a pending entry, a fill racing cancellation, rejected
cancellation, a held native cancel past its deadline, disconnect and
unconfirmed logout. A separate regression registers a peer cursor
increment on the exact final TX edge, with and without a native fault
and immediate adapter disconnect. `make formal-drain` checks 20 edges
in a reduced geometry for ready/valid stability, host fencing, zero
exposure before logout and successful post-transfer state.
`make waveform-drain` regenerates the native VCD-based image.
