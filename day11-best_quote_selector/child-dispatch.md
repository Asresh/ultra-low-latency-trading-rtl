# Per-venue child dispatch and settlement

A booked sweep can reserve shares across several venues. Its grant transfers
the whole bundle to one adapter, while each child has a separate transport
and venue outcome. [quote_child_coordinator.sv](quote_child_coordinator.sv)
tracks that interval. In an IOC gateway, one venue can accept an order and
fill it partially while a second venue's descriptor stalls. The coordinator
preserves both outcomes without retrying a child that might already be live.

```mermaid
flowchart LR
    G["Qualified native sweep grant"] --> B["Capture all children and token identity"]
    B --> T["Independent per-venue handoff lanes"]
    T --> V["Venue adapters"]
    V --> E["Versioned cumulative fill evidence"]
    E --> B
    T --> U["Missed response or ambiguous send"]
    U --> F["Fence the affected venue"]
    F -.-> T
    B --> P["Held terminal parent summary"]
    classDef grant fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef state fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef fault fill:#ffedd5,stroke:#c2410c,color:#431407
    class G,T,V grant
    class B,E,P state
    class U,F fault
```

## Native grant and child lifetimes

Connect the `grant_*` signals from
[quote_reserved_sweep.sv](quote_reserved_sweep.sv) directly. Capture occurs
only on the rising edge with `grant_valid && grant_ready && grant_applicable`.
The coordinator owns every child after that edge. The upstream allocator
moves all their shares to consumed in the same transfer. Each child retains
the complete native record. In order from its high bits, the record contains
venue, quote price, quantity, signed fee, source sequence and quote age.

Use the same instrument, venue, reservation-slot and field-width parameters
as the upstream planner. A snapshot contains a nonempty dense prefix of
ranked children, with distinct legal venues and positive quantities. A
nonzero reset-sampled `run_identity` namespaces deliveries across restarts.
A local watermark per upstream slot admits only increasing positive
generations during a run, even after the coordinator releases an old
bundle's storage.

`intake_status` qualifies the live input. Value 0 means the shape and
generation qualify, 1 denotes a non-applicable grant, 2 denotes an invalid
shape or lifetime, and 3 denotes an old generation. A full coordinator,
missing run identity, or malformed qualified offer holds ready low to
prevent an upstream inventory debit without downstream ownership. A
non-applicable offer can drain regardless of table pressure. Its transfer
creates no child or parent record. The native grant can lose applicability
while it waits, for example when an underlying quote changes.

`send_lifetime` and `proof_lifetime` are positive durations below half the
`TIME_W` counter range. Supply them with the grant and hold them stable
until the handshake. Send lifetime starts at that handshake. Proof lifetime
starts separately when each child is handed off. A duration expires at
equality. Use a continuously valid modular reference tick and keep
comparisons within the half-range horizon. The circuit treats an ambiguous
half-range age as an expiry.

## Parallel handoff and proof

Each venue has its own ready/valid lane. Lanes occupy ascending slices,
with venue zero in the low bits. Each payload contains run identity,
upstream reservation slot, reservation generation, grant tag, instrument,
buy flag, and the native child record, from most to least significant.
Several venues can accept children on the same edge. Each selects a
pending bundle in round-robin order. The output payload stays stable while
that venue's consumer holds ready low.

**Send only when valid, ready, and applicable are all high for that venue.**
A transferred but inapplicable offer does not transmit a child. An unsent
child that reaches its lifetime becomes terminal and cannot revive.
An offer disqualified by a temporary venue fence can be eligible again
before its send deadline. The fence can clear while that stable offer is
still held. Each child can transfer with applicability only once. After
that transfer, missing or uncertain evidence cannot cause an automatic retry.

An evidence command identifies the exact run, reservation slot, generation
and venue, and supplies a positive increasing serial and cumulative filled
quantity. The adapter sends it only after its original child handoff.
Cumulative quantity must stay within the child order and never decrease.
The adapter must retain its token through each venue response and assign
serials without wrapping. Allow serial room for a definitive result.

| Operation | Effect on a handed-off child |
| --- | --- |
| 0 UPDATE | Record cumulative fills while awaiting a definitive outcome. |
| 1 CLOSE | Record the final cumulative fill and confirm there is no longer outstanding exposure. A partial final fill is valid. |
| 2 NO_WIRE | Definitively confirm the order never reached the venue. Cumulative fill must remain zero. |
| 3 UNKNOWN | Record the known cumulative lower bound and hold the child uncertain. |

A missing response reaches the same uncertain state. An uncertain child
blocks new sends to its venue and leaves other venues independent. A new
valid definitive proof can clear the last uncertain child and permit a
waiting order to hand off on that edge. An UPDATE alone leaves uncertainty
outstanding. A contradiction on a recognized serial or terminal outcome
sets a sticky `venue_fault` and preserves the original evidence. A
coordinated reset clears this fault after reconciliation.

The independent evidence receipt contains status and the original
evidence fields in command order. Status 0 applies, 1 rejects malformed
identity or zero serial, 2 reports stale or unavailable identity or lower
serial, 3 reports evidence before handoff, 4 rejects impossible cumulative
quantity, 5 identifies a repeated proof, and 6 reports contradiction.
Proof is effective only on its input handshake. Consumer backpressure can
delay a later proof while established state and the other lanes progress.
A reclaimed token cannot be looked up and receives stale status.

## Settlement and recovery boundaries

One held parent summary becomes available after all children are
definitive. The packed fields run from high to low as follows.

| Field | Meaning |
| --- | --- |
| Identity | Run, upstream slot, generation, grant tag, instrument, buy flag |
| Planned, handed off, filled, expired, never sent | Five unsigned quantity totals. Planned equals handed off plus expired. Never sent is the subset of handed-off quantity later proved never to have reached the venue. |
| Uncertainty bitmap | Venues that were uncertain during the bundle's lifetime |
| Terminal state vector | For each venue, 0 absent, 4 definitive close, 5 definitive no-wire, 6 expired before handoff |
| Filled vector | Each venue's cumulative confirmed fill quantity |

Venue vectors index slot zero from the least significant bits. Each total
uses `QTY_W + $clog2(VENUES)` bits. Parent selection can complete bundles
out of arrival order and holds its output until accepted. A transmitted
parent whose expired child payload is still held keeps its storage until
that lane drains.

For a sweep whose second venue times out after handing off a child, keep
the parent awaiting venue reconciliation. Continue sending to healthy
venues and investigate the uncertain child via the recorded identity.
If late evidence confirms an IOC completed with a partial fill, the final
summary gives the exact fill and separates the sibling that may have
expired without an adapter handoff. The upstream charge remains conservative
until a real quote replacement. This coordinator records disposition
without restoring stale displayed shares.

Reset discards local ticket history, including any ambiguous exposure. A
live system must coordinate the planner and adapters, reconcile open
orders, and use a fresh run identity before accepting new traffic. It
must provide authoritative venue evidence for CLOSE and NO_WIRE.

## Verification

![Independent lanes preserve a late partial close while the stalled sibling expires](docs/child-waveform.svg)

The first grant transfers at 10 ns. Venue 1 accepts its child at 14 ns
while venue 0 remains stalled. At 22 ns an ambiguous proof fences venue 1,
and a child from another grant still hands off at venue 2. A definitive
five-share close at 34 ns resolves venue 1 as the first parent's unsent
child expires. The first summary holds five filled shares and ten expired
shares through parent backpressure.

Run `make test-child` for 11,166 exact sampled cycles, 639 handoffs,
6,614 evidence receipts, and 1,061 parent summaries across one, three,
and four venues. The linked reservation test debits all
12 planned shares on the actual native grant, hands off five, confirms
four filled, and expires seven. It then checks that the old inventory
stays debited and that a native quote replacement revokes a second
held grant without sending a child. `make formal-child` runs an
11-edge bounded proof of stable held fields, safe intake and handoff,
and parent and child quantity conservation. The four cover checks reach
uncertainty, contradiction, terminal parent publication, and a parent
with both a partial fill and an expired child. Use `make child-waveform`
to regenerate the checked trace.
