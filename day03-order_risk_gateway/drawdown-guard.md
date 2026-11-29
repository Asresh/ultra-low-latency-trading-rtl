# High-water drawdown and mark-stream circuit breaker

The [drawdown guard](risk_drawdown_guard.sv) tracks a signed absolute mark and its high-water value for each enrolled account. It raises a sticky fault on a limit breach, loss of fresh marks, sequence discontinuity, or conflicting replay. The combined halt request is visible to the [native order gateway](hft_order_risk_gateway.sv) on the fault edge. Existing fills and cancellations can still reconcile.

A proprietary trading gateway can enroll a strategy with a trusted, sequenced portfolio mark from its accounting service. At a high-water value of 20 and loss cap of 25 units, a fresh mark of −5 trips the guard. A same-edge order authorization sees halt before it commits. A previously admitted order retains its real venue lifecycle. The integration chooses trusted mark provenance, fixed-point units, freshness cadence and any operator recovery policy.

```mermaid
flowchart LR
    L["Signed absolute mark + sequence + tick"] --> V["Check account and policy generation"]
    V --> H["Exact peak and unsigned drawdown"]
    V --> T["Duplicate, gap and freshness detection"]
    C["Generation-qualified limits"] --> H
    C --> T
    H --> F["First fault and same-edge halt"]
    T --> F
    F --> G["Native order admission commit"]
    G --> R["Existing fill and cancel reconciliation"]
    F --> O["Held diagnostic receipts"]
    classDef feed fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef gate fill:#fce7f3,stroke:#be185d,color:#500724
    classDef native fill:#dcfce7,stroke:#15803d,color:#052e16
    class L,V,C feed
    class H,T,F,O gate
    class G,R native
```

## Baseline, high-water value and time

Use a common signed integer representation for each account's mark. ARM supplies a contemporaneous baseline and initializes its peak. The exact drawdown is `max(previous_peak, fresh_mark) - fresh_mark`. Its unsigned width is the same as the signed input width, which can represent the full difference between the most positive and most negative signed values. A drawdown greater than or equal to the enabled positive cap trips, records the offending mark and latches its reason.

Each accepted fresh mark advances an exact unsigned sequence by one. An exact repeat of the previous value, tick and sequence reports duplicate without refreshing the watchdog. An altered repeat or a skipped sequence trips without replacing the trusted mark. A stale policy generation returns a held rejection without changing account state. Sequence counters saturate and do not wrap.

`now_tick` is absolute, unsigned, nondecreasing time across all enrolled accounts. Equal adjacent ticks are legal. The mark tick may lie behind the current tick within the age limit. It must also be nondecreasing relative to the last accepted mark. A future, too-old or regressing sample faults its account. A backward reference clock faults all active accounts and latches global clock evidence. The watchdog trips once `now_tick - last_tick` is strictly greater than the active age cap. A mark arriving after that boundary cannot retroactively prevent the halt. Design the timestamp width and coordinate resets before wrap.

## Commands and priority

Both request channels use ready/valid, with independent held receipts. A control transfer takes priority over a mark on the same edge. The watchdog and clock monitoring continue regardless of output stalls. Control replies include the selected account, generation, active state, native mark cursor, limits and first trip reason. Mark replies return the retained signed peak/value, tick, sequence and exact unsigned drawdown.

| Control opcode | Required operands and effect |
| ---: | --- |
| 0 · ARM | Exact prior generation, positive limits, fresh baseline tick/value/sequence. Activates the account and establishes a new baseline. |
| 1 · SET LIMITS | Exact current generation and new positive limits. Zero baseline fields. Retain high-water and cursor. Tightening may trip on the applying edge. |
| 2 · DISARM | Exact current generation and zero payload. Deactivate an untripped account. |
| 3 · INSPECT | Exact current generation and zero payload. Read the retained state, including after a halt. |

A successful write advances the selected account's nonwrapping policy generation. A tripped account retains its first reason until coordinated reset. A native admission halted by this guard remains halted under the native gateway's sticky policy. Reset only after reconciling outstanding venue state and establishing a fresh mark-source interval.

| Status | Meaning |
| ---: | --- |
| 0 | Accepted or inspected |
| 1 | Invalid account |
| 2 | Invalid control shape or baseline sequence |
| 3 | Stale account generation |
| 4 | Account already enrolled |
| 5 | Account halted or watchdog already due |
| 6 | Repeated exact mark |
| 7 | Mark sequence discontinuity or exhaustion |
| 8 | Invalid sample or reference clock |
| 9 | Inclusive drawdown limit reached |
| 10 | Policy generation exhausted |
| 11 | Account not enrolled |
| 12 | Conflicting last-sequence replay |
| 13 | Watchdog reason retained in the account |

## Checked native handoff

![A loss trip coincides with order commit, followed by a real fill and cancellation](drawdown-waveform.svg)

The second order reaches native commit at 175 ns on the same edge as the loss mark. Native status 19 denies it and leaves the first order's reserve at 140. A fill for the first order then records executed value 57 and leaves reserve 80. Cancellation removes the remaining reserve while the executed value remains 57.

```sh
make test-drawdown
make DRAWDOWN_SEED=59273 DRAWDOWN_CYCLES=1750 test-drawdown
make lint-drawdown synth-drawdown formal-drawdown drawdown-waveform
```

The [integer reference](risk_drawdown_vectors.py) compares independent account and clock-state projections on every edge. Singleton, default and odd geometries test exact signed extrema, same-edge limit changes, duplicate versus conflict, sequence gaps, watchdog expiry, invalid timestamp, global regression, generation exhaustion and held receipts. The [native link fixture](tb_risk_drawdown_link.sv) checks the actual three-stage admission commit and later reconciliation. [Bounded formal](formal/drawdown.sby) checks sticky faults, stable replies and state ownership through 15 edges. The generic guard synthesizes to 12,162 cells at default geometry. Device implementation sets the achievable clock.
