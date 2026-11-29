# Scheduled rolling-window quota permits

The [scheduled quota ledger](scheduled_quota_ledger.sv) reserves future transmit capacity before an adapter's planned launch. It checks each overlapping port and session window against already sent and already reserved cost. A session can cancel a permit, let it expire, or claim it exactly once at its scheduled tick. After a claim, the consumption stays in rolling history even when the adapter retires or reuses that ticket slot.

A trading gateway can use this to prepare a timed batch of cancel and replace messages under a shared outbound throttle. Suppose a port can send ten weighted units in any three ticks. A strategy reserves five units at tick 11. A different session then requests six units at tick 10. The window ending at tick 11 would carry eleven units, so the second reservation is denied. Two units at tick 10 fit. Each strategy still needs a real adapter transmit slot and must present the matching permit on the corresponding tick. This tracks a distributed gateway's local quota. The venue can independently reject any submitted message.

```mermaid
flowchart LR
    H["Per-port and session window policy"] --> P["Peak for every overlapping window"]
    D["Requested owner, cost and future tick"] --> P
    R[("Live scheduled permits")] --> P
    S[("Exact spent history")] --> P
    P -->|"Fits both scopes"| R
    T["Transmit adapter has a slot"] --> C["Compare owner, generation and exact tick"]
    R --> C
    C -->|"Claim and handoff share one edge"| S
    P --> A["Held control receipt"]
    C --> W["Held claim receipt"]
    classDef plan fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef store fill:#fef3c7,stroke:#a16207,color:#422006
    classDef tx fill:#dcfce7,stroke:#15803d,color:#052e16
    class H,D,P,A plan
    class R,S store
    class T,C,W tx
```

## Tick and capacity model

`now_tick` is an unsigned nondecreasing absolute time. It may remain constant across several clock edges or jump forward. A backward sample immediately prevents authorization and latches `time_fault` at the clock. Reset clears the time fault and all ledger state. Arrange coordinated reset before the counter wraps.

Configure each scope with a width in ticks and a maximum cost. For window width `W`, one ending at `e` covers `(e-W, e]`. A candidate due at `d` is in exactly the `W` windows ending at `d` through `d+W-1`. The [peak block](quota_calendar_peak.sv) checks both dimensions over all those windows. It computes each event's signed distance from `d` without unsigned wrap and clips irrelevant distances before comparison. Accepted reservations and definitive claims contribute at the same scheduled tick. An expired, unspent permit contributes nothing to future decisions. The claim moves a cost from the ticket table to the stamped history on one edge.

`SPAN = 2**SPAN_LOG` sets the maximum window and reservation lookahead. A requested tick must fall in `now_tick <= due < now_tick+SPAN`. The stamped history retains sent cost by exact tick and does not alias older entries after the ring address wraps. The default geometry is three sessions, six tickets and a four-tick span. Use `TICK_W > SPAN_LOG` and positive session, ticket, cost, epoch and generation parameters.

## Control interface

Control is ready/valid. Each accepted request reserves one reply, which remains held under `ctl_m_ready=0`. The reply echoes the tag/slot and reports the policy epoch. Profile operations return profile values. Ticket operations return the named slot's resulting generation, owner, absolute due tick, cost and state. Ticket views may safely inspect the current-generation empty slot to discover its starting generation. A rejected reservation with status LIMIT still returns both prospective peaks, with scope bit 0 for port and scope bit 1 for session.

| Operation | Required fields beyond tag |
| ---: | --- |
| 0 · SET PORT | Expected policy epoch, width and cap. Other payload fields are zero. |
| 1 · SET SESSION | Session plus the SET PORT payload. |
| 2 · RESERVE | Session, slot, expected current slot generation, expected policy epoch, due tick and nonzero cost. Width is zero. |
| 3 · CANCEL | Slot and exact ticket generation. Other payload fields are zero. |
| 4 · VIEW TICKET | Slot and exact ticket generation. Other payload fields are zero. |
| 5 · VIEW PORT | All payload fields zero. |
| 6 · VIEW SESSION | Session. Other payload fields zero. |

A disabled profile has zero cap and zero width. Changing any profile advances one policy epoch and requires no live permits and no spent cost still in the maximum history span. This gives the new profile a clean measurement interval and preserves outstanding capacity that the old policy promised. Successful RESERVE increments the slot's generation and makes it live. SPENT, RELEASED, and EXPIRED slots can be reused with compare-and-swap against the retained generation. Policy epochs and ticket generations saturate. A slot with an exhausted generation can still resolve a live permit.

| Status | Meaning |
| ---: | --- |
| 0 | Operation accepted |
| 1 | Bad indexed key |
| 2 | Bad field, unsupported operation or tick outside lookahead |
| 3 | Slot generation, session ownership or policy epoch mismatch |
| 4 | Absolute clock regressed |
| 5 | Permit slot in use or profile change conflicts with live quota history |
| 6 | Generation or policy epoch exhausted |
| 7 | A required scope has no enabled profile |
| 8 | At least one overlapping window exceeds its cap |
| 9 | Claim arrived before its scheduled tick |
| 10 | Claim or cancellation arrived after its scheduled tick |
| 11 | Permit is absent, spent or already released |

## Launching from a permit

The adapter owns the transmit payload and a launch opportunity. It submits a claim with slot, generation, session and diagnostic tag when the payload can transfer on that same edge. `claim_ready` only says the claim receipt slot can accept a record. `claim_fire` is the actual permission pulse. Use it as the transmit commit enable. The held claim acknowledgement is an audit record. A consumer that waits on it before transmitting has already missed the required rendezvous. The adapter must apply the same reset and discontinuity policy to any queued payloads.

A claim transaction has priority over control on a simultaneous edge. An unsuccessful claim consumes its receipt slot and leaves all quota accounting unchanged. An early claim can retry its exact ticket at the correct tick. A full held claim receipt can delay an attempt past its due tick, at which point the controller reports LATE without launching. Any remaining capacity can receive another reservation after the expired permit is released from active accounting.

## Checked waveform and reproduction

![A future shared-window denial followed by exact-tick claims and a late attempt](quota-calendar-waveform.svg)

At 115 ns the request for six units fails with a shared peak of eleven. At 155 ns the early attempt reports status 9. At 165 ns the authorized tick-10 claim transfers, taking priority over a cancellation offered on the same edge. The tick-11 reservation claims at 205 ns. At 215 ns a further reservation fails because it would overlap both already-spent events. A separate tick-13 permit is reported late when attempted on tick 14.

```sh
make test-calendar
make CALENDAR_SEED=108107 CALENDAR_CYCLES=2300 test-calendar
make lint-calendar synth-calendar formal-calendar calendar-waveform
```

The [independent reference](calendar_quota_vectors.py) enumerates windows over a Python timeline, then compares control, claims, and replies on every [pin-bench](tb_scheduled_quota_ledger.sv) edge. Three geometries cover port-only and combined caps, same-edge cancellation, same-tick accumulation, stale and expired one-shot tokens, maximum ticks, input reset and both held output channels. The 16-edge bounded tasks cover launch, overlap denial and cancellation and verify exact allowed time, stable receipts and claim accounting. The default implementation synthesizes to 23,151 generic cells. Clock frequency and resource use after mapping depend on the selected device. [Formal tasks](formal/calendar.sby)
