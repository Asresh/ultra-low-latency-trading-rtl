# Shared self-match protection for quote adapters

The [self-match guard](quote_self_match_guard.sv) is a shared reservation point for separate quote adapters that can enter the same venue matching pool. One strategy's quote-to-order bridge knows about its own bid and ask. Another strategy can still be working an opposite order. A central guard lets those adapters check the same ownership scope before adding a potential resting order.

```mermaid
flowchart LR
    B["Strategy A quote bridge"] --> A["Arbitrate candidate adds"]
    X["Strategy B order adapter"] --> A
    A --> S["Instrument, venue and ownership group"]
    S --> R["Compare reserved and live opposite prices"]
    R --> Q["Ordered grant or crossing receipt"]
    Q --> V["Venue adapter"]
    V --> E["Definitive venue evidence"]
    E --> R
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef ledger fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef output fill:#fef3c7,stroke:#d97706,color:#451a03
    class B,X,A input
    class S,R,E ledger
    class Q,V output
```

## Scope and admission

A candidate supplies a preassigned lease slot, instrument, venue matching pool, ownership group, side, unsigned price in common ticks, positive quantity, and a correlation tag. Every independent router within the same matching pool must agree on instrument, price unit and ownership group. A venue's separate connection IDs can share a matching pool identifier. An upstream arbiter holds a candidate and its identity until `s_valid && s_ready`.

The guard admits at most one candidate per rising edge. It compares with opposite-side rows sharing all three scope fields. A buy at or above an owned ask, or a sell at or below an owned bid, crosses. Equality matters because both orders could execute against the same participant. Provisional reservations and venue-confirmed working rows both constrain the comparison. The lowest matching slot supplies a deterministic reason for denial.

| Admission status | Meaning |
| ---: | --- |
| 0 | Reserved. The adapter can submit the original order after consuming this receipt. |
| 1 | Invalid slot, instrument, or venue, or zero quantity. |
| 2 | Requested slot is already reserved or live. |
| 3 | Slot ran out of nonreusable generations. |
| 4 | An owned opposite-side order crosses the candidate, including equality. |

The admission receipt echoes the command and records a nonzero generation on success. A crossing includes the blocking slot, generation, price and its confirmed flag. For other statuses the blocking slot is the sentinel `SLOTS` and other blocker fields are zero. A reservation is active from input acceptance, including while its grant waits on the return channel. Send only a grant-qualified order. An adapter may conservatively reject the candidate when other risk checks fail, then release that reservation after it knows the venue never saw the order.

## Venue evidence and slot reuse

The trusted adapter submits evidence through the independent `e_valid && e_ready` transfer. The slot and generation must refer to the exact reserved order. Holds on the evidence receipt channel delay further evidence acceptance. They do not stop admission against the current retained state. Evidence accepted on the same edge as a candidate is applied before the candidate check.

| Operation | Allowed transition |
| ---: | --- |
| 0 ACCEPTED | Reserved to live after definitive venue acceptance. |
| 1 NEVER_LIVE | Reserved to free after definitive rejection or confirmed local discard before a send. |
| 2 CLOSED | Live to free after authoritative full fill or final cancel. |

Evidence status 0 applies, 1 names an invalid slot, 2 names no active matching generation, and 3 is an illegal transition. The receipt echoes the order token and reports the old token's phase before and after the operation (0 free, 1 reserved, 2 live). This remains true when a new reservation reuses the slot on the same edge. A late duplicate for the old generation has no effect. Partial fills and an unacknowledged, failed, or ambiguous cancel keep the row present. Cancel messages bypass the add gate and only final evidence removes a price constraint.

When placing this after [the quote-to-order bridge](order-bridge.md), consume revoked bridge offers without issuing a guard request. For an applicable add, retain the bridge's full action identity alongside the guard request. A local denial can return a failed add acknowledgment to the bridge without a wire send. A success reserves space for a physical send, with the eventual adapter result delivered separately to the bridge and guard. Use the adapter to map bridge action identity to the exact reservation token. Issue an explicit bridge rearm when a previously denied quote is safe to retry. The hardware does not infer outcome from timing or market-data changes.

For example, one strategy can continue working its ask at 100 while another strategy produces a bid at 101. The guard denies the latter without interfering with an independent ask at 104. A definitive close of the ask at 100 allows an eligible retry. Orders in another matching pool or ownership group remain independent. The comparison covers orders enrolled through this guard, so production adoption must coordinate all sellers and buyers in the selected scope. Reset discards local evidence and resets generations. Reconcile venue exposure and exclude retained old messages before reset or a new session.

## Verification

![An external own order blocks another strategy until a confirmed close](self-match-waveform.svg)

A bid at 100 reserves slot 0 at 25 ns while the receipt waits. An ask at 100 is offered from 40 ns and denied at 55 ns against the provisional reservation. At 65 ns trusted acceptance makes slot 0 live and the competing ask remains blocked. A stale close is ignored at 75 ns. The matching close and replacement ask both transfer at 85 ns. The guard can then grant the ask on the same edge without a gap in protection.

Run `make self-match-test` for 9,951 exact cycles across three slot geometries, including 4,499 admission and 5,124 evidence receipts. The independent Python oracle reconstructs scope filters, prices, generations, ready states and every reply. A separate fixture wires the real quote-order bridge through the guard and a simulated venue. It checks one cross-strategy block, unaffected ask entry and successful bid retry after authoritative closure. The bounded formal check exercises both provisional and confirmed crossing, same-slot retirement and reuse, absence of retained crossing pairs, and stable held receipts. Use `make self-match-waveform` to regenerate the measured trace.
