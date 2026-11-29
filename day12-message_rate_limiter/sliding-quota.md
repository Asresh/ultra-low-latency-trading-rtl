# Exact rolling-window admission and retry

A token bucket permits bursts according to its refill balance. Some
gateways also need to enforce an exact rolling message or byte cap
because the exchange or upstream session defines a maximum over a
recent interval. [The rolling quota guard](sliding_quota_guard.sv)
checks one shared port budget and one private session budget against
the exact admission history. Each admission spends the same cost in
both scopes or in neither.

A single egress adapter serving several order sessions can use the
shared limit to control aggregate message count and separate limits for
session-level pacing. Pass cost one to count messages, or pass the
normalized byte cost for an exchange adapter that budgets by size. A
caller can schedule a limited offer once the earliest possible retry
tick arrives. Use the native rate scheduler when deferred queueing and
fair service are needed separately.

```mermaid
flowchart LR
    C["Compare-and-set profile updates"] --> R["Port and session policies"]
    M["Session, absolute tick, cost"] --> T["Capture candidate"]
    T --> P["Project port window"]
    T --> S["Project private window"]
    R --> P
    R --> S
    H["Exact timestamped cost wheels"] --> P
    H --> S
    P --> A["Joint decision or later retry tick"]
    S --> A
    A -->|"Admit both debits"| H
    A --> O["Decision and usage"]
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef state fill:#dcfce7,stroke:#15803d,color:#14532d
    classDef result fill:#fef3c7,stroke:#d97706,color:#451a03
    class C,M,T source
    class R,P,S,H state
    class A,O result
```

## Window semantics

A length W at current tick t includes admitted costs at t through
t−W+1 inclusive. The cost of the current candidate is compared
against the remaining capacity after that history. Repeated
admissions at a single tick accumulate in the same timestamped
physical entry. Timestamp comparisons distinguish reused slots after
the wheel wraps. The hardware stores 2^HISTORY_LOG distinct recent
tick positions, with a default of eight. Writes can select windows
from one tick through that retention span. Use a tick width larger
than HISTORY_LOG. The derivation depends on absolute time without
input tick wrap during a running instance.

One watermark covers all traffic. A valid nonzero-cost request with
an in-range session advances it, including when the request is
limited, impossible, or disabled. A backward request reports BAD_TICK
and leaves the watermark unchanged. Use the same absolute clock for
all logical sessions. In test and replay environments, equal ticks
are permitted.

A held output retains its original tag, tick, profile epoch, usage,
blocking scopes and retry word. Local admission commits one clock
after acceptance. With a ready sink and no control traffic, successive
offers can be accepted every two clocks. The optional payload wrapper
separates admission from the actual TCP or MAC transfer. A wire-time policy requires a final-stage
governor tied to the transmitted handshake. [Payload forwarding RTL](sliding_quota_gate.sv)

## Profile changes

The port row is selected by `cfg_private=0` and session zero. Set
`cfg_private=1` to select one configured session. Enabled rows require
a valid positive length and limit. A disabled row requires both
fields to be zero. Both scopes must be enabled before an admission
can pass. Changes retain prior admitted costs within physical
retention. Toggling a row or widening its window therefore still
charges each prior admission that falls within the new interval.

Each accepted legal write supplies the current `cfg_expected_epoch`.
Results are 0 updated, 1 invalid fields or key, 2 expected epoch
mismatch, or 3 exhausted epoch. A successful write increments the
active epoch. It stops incrementing at the maximum representable
value. Reset opens a new epoch namespace and empties the profiles and
history. Each receipt echoes the observed epoch, updated on success.
Configuration transfers take priority over new traffic and never
interleave with a stored candidate's projection. A configuration
receipt and an admission receipt can retire independently.

## Admission receipt

| Status | Meaning |
| ---: | --- |
| 0 | Both budgets charged atomically. |
| 1 | At least one budget has insufficient current capacity. |
| 2 | Session encoding is outside the table. |
| 3 | Offer cost is zero. |
| 4 | Timestamp precedes the watermark. |
| 5 | Either required profile is disabled. |
| 6 | Cost exceeds at least one configured limit even with an empty window. |

Usage fields report the pre-admission sums. Blocking bit 0 identifies insufficient shared balance. Bit 1 identifies
insufficient private balance. The fields are zero for invalid or disabled
requests. A pass returns the current tick as its retry word. A limited
receipt finds each blocking scope's first capacity release, then uses
the later of those ticks. This is exact given the recorded admissions
and unchanged policy, assuming no additional accepted traffic.
The retry-valid bit clears for an impossible offer or if the first
retry would exceed the maximum time encoding.

For example, with a shared limit of five and a session limit of four
over eight ticks, admitting cost three at tick one leaves the session
with one available. A subsequent cost-two request at the same tick
has enough shared capacity. It is blocked on the session until tick
nine, when the earlier tick falls out of the window.

The optional gate forwards only passes and sends every receipt on
its audit output. Sink handshakes can occur in either order. The
audit bus packs status, session, tag, tick, epoch, shared usage,
private usage, blocking bits, retry-valid, and retry tick from high
to low. Reset discards whichever halves have yet to transfer.

## Checked waveform and tests

![A held rate-limit receipt identifies its private-scope block and exact retry](sliding-waveform.svg)

The two profiles commit at 45 and 55 ns. The cost-three offer
transfers at 65 ns. The affected cost-two offer transfers at 95 ns,
and its receipt appears at 105 ns with blocking bits 2 and retry
tick 9. It holds through the ready stall. At 145 ns the old receipt
transfers while a replacement offer enters. The cost-one replacement
passes at the same logical tick without using the rejected cost.

`make test-sliding` checks 14,400 exact Icarus cycles, 3,304
admission receipts and 5,029 configuration receipts across three
geometries. An independent Python oracle reconstructs budgets from
chronological admissions. The test matrix covers all arrival and
configuration verdicts, repeated ticks, old ticks, reconfiguration,
held results, and near-exhausted timestamps. Five host tests check
release boundaries and history preservation. The payload integration
bench holds the audit and transmit sinks separately and compares the
complete forwarded data and admission identities. `make formal-sliding`
checks 16 edges and reaches three witnesses. `make synth-sliding`
checks the default generic structure, and `make waveform-sliding`
regenerates the trace.
