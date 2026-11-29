# Average-cost position valuation

A trading gateway can attach a bounded ledger to each account/instrument pair and update its cost basis from accepted fills. A typical use is to reconcile the remaining basis, fees, realized P&L and unrealized mark after a position is reduced or flips direction. The ledger represents price, basis and P&L in integer raw price units. The same fixed-point scale applies to prices, marks and fees. Its weighted-average convention is explicit so an audit or reporting system can reproduce the same quantities. [Position ledger](position_basis_ledger.sv)

```mermaid
flowchart LR
    T["Fill metadata and native request"] --> N["Two native notional lanes"]
    T --> K["Ordered metadata FIFO"]
    N --> A["Ticket and side association"]
    K --> A
    A --> C["Classify add, close or reversal"]
    C --> D["Exact anchored basis allocation"]
    C --> F["Signed fees and realized P&L"]
    D --> P["Atomic position commit"]
    F --> P
    S["Mark, read and sealed checkpoint"] --> P
    P --> O["Tagged state and valuation result"]
    classDef in fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef calc fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef out fill:#dcfce7,stroke:#16a34a,color:#052e16
    class T,N,K,S in
    class A,C,D,F calc
    class P,O out
```

## Accounting rules

A slot stores a direction, open share count, remaining basis, anchor share count and cost, allocation remainder, cumulative gross realized P&L, and cumulative signed fees. Long basis is the raw opening cost. Short basis is the raw opening proceeds. Prices and execution quantities are positive. A mark may be zero. Position direction is explicit and a flat position clears its basis, anchor, remainder and direction.

A same-direction fill adds its exact raw value to the remaining basis and reanchors the combined position. For an opposite-direction fill, let A be the current anchor shares, C their raw basis, q the shares closed by this fill, and r the previous remainder. Compute

```text
allocated, remainder = divmod(C*q + r, A)
remaining_basis      = prior_remaining_basis - allocated
```

This releases the difference between two floored cumulative allocations. Splitting one reduction into multiple fills within the same anchor produces the same total released basis. On a full close the remaining basis is released exactly. If a fill crosses zero, the close realizes against the previous position and the excess starts a new anchor for the opposite direction at the same execution price. A subsequent same-direction add reanchors from the exact remaining integer basis at that point. [Divider](cash_variable_divider.sv)

For example, buying three shares at raw price 9 and one at 10 creates 37 units of basis for four shares. Two one-share closes release 9 and 9, with remainders 1 and 2, leaving basis 19 for the last two shares. A single two-share close produces the same 18-unit release. Then selling four at 12 releases all 19 units from the old long, realizes +5, and opens a two-share short with basis 24. If a later mark is 5, that short has +14 of unrealized P&L.

Gross realized P&L for a long close is closing price times closed shares minus released basis. For a short close it is released basis minus closing value. A mark uses the corresponding direction to compare current value with remaining basis. Cumulative net realized P&L subtracts cumulative expense from cumulative gross realized P&L. Standalone fees use signed raw units. Positive values are expenses and negative values are rebates. They are recognized on each accepted fill, including fills that open a position.

Per-fill products, the divmod numerator and the signed cumulative additions use widened integer fields. A fill whose shares, basis, gross realized, fee total or net cannot be represented returns the prior state and keeps the expected sequence. Short/long crossing, fee/rebate signs and full-width prices and quantities are covered by the reference campaigns.

## Native settlement and ordered ownership

`position_settlement_link` connects the standalone ledger to the existing two-lane `notional_pair`. It retains the original book, epoch, fill sequence, caller tag, raw price, quantity and side in a two-entry metadata FIFO. It substitutes an internal ticket on the calculator request and checks the returned ticket and side before offering the fill to the ledger. External tags may repeat. The internal ticket can roll over with only two requests in flight. An upstream limit, validation failure or wrong ticket yields a ledger receipt with no committed fill. [Native link](position_settlement_link.sv) · [Two-lane notional calculator](notional_pair.sv)

The accompanying native fee is already in whole cash units, so the link shifts it by `PRICE_FRAC` to match the ledger scale. Cost basis uses the retained raw price and quantity, including low bits discarded by the native whole-unit gross. Native request validation and limits use that calculator’s rounding policy. The linked notional path computes nonnegative fees. A caller with signed raw rebate evidence can use the standalone ledger input. An upstream status of seven marks either mismatched ticket/side ownership or a scaled fee outside the signed ledger range.

Management commands stay behind earlier native fills. Ledger state and output order are separate. A result commits before its response transfers, and the response stays stable while the sink holds ready low. Native and position clocks are shared. Reset flushes both pipelines and their metadata at the same edge. The composed calculator is stateless, so a later ledger rejection requires no compensation in the calculator.

## Commands and checkpoints

A caller maps each book index to one account/instrument and provides the authoritative fill sequence and positive epoch. Commands transfer on `s_valid && s_ready`. The next sequence advances on a successful fill and saturates at the all-ones value after that sequence is accepted once.

| Opcode | Contract |
| ---: | --- |
| 0 OPEN | A sealed or unused book and a strictly greater epoch. Start flat with zero cumulative gross P&L and fees at the supplied sequence. |
| 1 FILL | Active book, exact epoch and next sequence, positive price and size, direction and fee. |
| 2 MARK | Matching epoch, zero request sequence, current raw mark price. Read including after SEAL. |
| 3 READ | Matching epoch and zero request sequence. Report state including a sealed book. |
| 4 SEAL | Active matching book and exact next sequence. Freeze the slot and return its complete state. |
| 5 RESTORE | Inactive book, strictly greater epoch, explicit new sequence and a mathematically valid packed seed. |

The response echoes operation, book and tag, native verdict, epoch, expected sequence, active/exhausted bits and packed position state. A successful fill also reports released/opened basis and signed realized delta. MARK reports signed unrealized P&L. Other responses show zero in these operation-specific amounts. The packed state from most to least significant field is short bit, held shares, remaining basis, anchor shares, anchor cost, remainder, signed cumulative gross realized P&L and signed cumulative fees. [Field encodings](position_basis_fields.svh)

| Status | Meaning |
| ---: | --- |
| 0 | Accepted |
| 1–3 | Invalid book, opcode or request fields |
| 4–6 | Epoch mismatch, inactive book or attempted open while active |
| 7–9 | Sequence mismatch, exhausted sequence or invalid checkpoint |
| 10–12 | Position capacity, signed P&L/fee capacity or upstream rejection |

A checkpoint must satisfy bounds on remaining and anchor quantities and costs. For an open position, the accounting identity is `(anchor_qty - held)*anchor_cost = (anchor_cost - remaining_basis)*anchor_qty + remainder`. Its remainder must be less than anchor shares. A restored flat position still retains its signed cumulative amounts. Persist a successful SEAL receipt with the external account/instrument mapping and the price scale. The host compiler audits the actual hardware reply, validates the signed balances and basis remainder, and can save a checksummed file for restore in a newer epoch. [Checkpoint compiler](position_checkpoint.py)

```sh
make position-test position-lint position-synth position-formal position-waveform
make POSITION_SEED=19308 POSITION_EVENTS=240 position-test
python3 position_checkpoint.py inspect build/position/wave-sealed.json
python3 position_checkpoint.py restore build/position/wave-sealed.json --epoch 2 --sequence 0 --tag 41
```

## Verification and measured waveforms

The verifier uses exact Python fractions to calculate the difference of two cumulative anchored allocations. Four hardware geometries cover a singleton with narrow signed overflow, full 32-bit price and quantity extremes, seeded long/short status changes, split-close equivalence, checked restores, command and output stalls, and reset during a partial divide. The native fixture queues two differently routed fills with the same caller tag, injects one bad native return ticket, retries rejected fills at the same sequence, and resets with both native lanes occupied. [Reference model](position_basis_model.py) · [Native and direct harness](tb_position_basis.sv)

The 21-edge bounded formal proof covers two books and checks exact remainder conservation, isolated writes, flat canonicalization and response hold. It also reaches partial reduction with a nonzero remainder, reversal, overflow and an accepted restore. Generic synthesis checks structural consistency. The partial reduction uses a reusable sequential divider, so its bounded simulation latency is wider than a same-direction fill or a full close. Frequency and throughput on a specific FPGA require routing with the integration constraints. [Formal tasks](formal/position_basis.sby)

![Partial closes retain their allocation residue until a valid restore and reversal](position-cost-basis.svg)

A close at 655 ns releases nine raw units and leaves remainder one. The next close publishes at 935 ns with total remaining basis 19 and remainder two. The response holds until ready rises at 1,030 ns. A checkpoint with a changed remainder rejects at 1,045 ns. The following valid restore reuses the old state. At 1,085 ns, a reversal returns gross +5 and opens a two-share short with basis 24. Two marks return +14 and −14. Negative fields appear in two’s-complement form.

![Two native fills preserve their separate book and raw basis across output backpressure](position-native-link.svg)

Two fills enter on successive clocks at 65 and 75 ns with caller tag `0x8041`. At 935 ns the first response reports book zero with raw basis 768 and holds while the sink is paused. Book one then reports an independent short basis of 129 at 1,055 ns. A management mark follows those fills. The first native limit rejection appears at 1,935 ns, followed by an unsupported fee input. The link preserves the prior book state and expected fill sequence for both rejects.
