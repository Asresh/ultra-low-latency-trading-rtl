# Atomic multi-party cash netting

The [cash net settlement engine](cash_net_settlement.sv) accepts an ordered batch of bilateral transfers in one settlement currency. It calculates each party's net amount, checks cumulative debit limits and numeric range, and proposes a deterministic sequence of payments. An explicit matching commit publishes the signed account balances and advances that currency's batch sequence on one edge.

A clearing or accounting adapter can consolidate several fees, fills or credits that already share a settlement currency. Three transfers of 20 from A to B, 12 from B to C and 5 from C to A produce net debits and credits of +15, −8 and −7. The proposed payments are 8 from A to B and 7 from A to C. The allocation of net payments depends on account order. Integration can emit the committed plan to a settlement engine after the tagged authorization.

```mermaid
flowchart LR
    F["Normalized same-currency cash legs"] --> R["Validate exact batch and row ownership"]
    R --> D["Add to payer, subtract from payee"]
    D --> C["Check signed bounds and debit limits"]
    C --> M["Match earliest outstanding debtor and creditor"]
    M --> P["Provisional payment stream"]
    P --> V["Matching decision and halt check"]
    V -->|"Commit"| B[("Signed balances and currency cursor")]
    C --> T["Held terminal diagnostic"]
    V --> T
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef math fill:#fef3c7,stroke:#a16207,color:#422006
    classDef publish fill:#dcfce7,stroke:#15803d,color:#052e16
    class F,R input
    class D,C,M,P math
    class V,B,T publish
```

## Signed balance and canonical payment calculation

Each row adds a positive `AMOUNT_W` magnitude to the payer and deducts the same amount from the distinct payee. The signed batch vector uses `AMOUNT_W + ceil(log2(MAX_ROWS+1)) + 1` bits. The widened signed cumulative sum is range-checked before publication. A positive stored balance counts net cash sent, and a negative balance counts net cash received, relative to the reset interval.

The debit limit checks entries where the batch would increase cumulative debit. A lowered limit still permits balance-reducing transfers. Limits only constrain positive debit growth beyond their ceiling. A failed batch preserves every previous balance. Each currency has its own balance book and exact nonwrapping batch sequence. Replaying a successfully committed sequence cannot apply its transfers again.

The planner visits debtors and creditors in increasing account index. For the earliest unmatched pair it emits their smaller residual, then reduces both residuals together on the plan transfer edge. Every payment uses distinct accounts and a positive magnitude; the full ordered plan exactly conserves each party's net amount. A balanced cycle with no net obligations emits no payments and can still commit. The plan is advisory until the complete terminal result identifies the batch as committed.

## Ready/valid transaction

1. Set an account's debit ceiling with a generation-checked config write. Positive debit is disabled by default. The write advances the shared nonwrapping policy epoch. The reply retains its status and resulting epoch.
2. Transfer BEGIN with one currency, a correlation tag, a supported positive row count, the current policy epoch, and the currency's exact next batch sequence. Configuration waits while a batch is in progress.
3. Supply the exact ordered rows with the same tag, distinct in-range parties, positive amounts, and last on the declared final row. A foreign tag or invalid row aborts the upload. `abort_request` can cancel the upload before its last accepted row.
4. The engine checks one account's resulting balance per clock. If all accounts qualify, it serializes the canonical payment plan under independent backpressure. Query continues to expose committed balances and the previous sequence. If any account fails, no plan is emitted.
5. After the final plan word, send a decision with the exact tag and commit bit. `halt_commit` sampled on that edge rejects a requested commit without changing balances or cursor. An abort or foreign decision also preserves state.
6. Consume the terminal receipt. It carries the attempted and resulting next sequence, policy epoch, blocked-account mask and number of plan transfers. The final representable sequence can commit once; further BEGINs for that currency report exhaustion.

| Terminal status | Meaning |
| ---: | --- |
| 0 | Committed; all balances and the currency cursor publish together |
| 1 | Invalid batch header |
| 2 | Stale policy epoch |
| 3 | Invalid or unowned transfer row |
| 4 | Upload or decision aborted |
| 5 | Accumulated signed balance would overflow |
| 6 | Positive debit change would exceed a configured limit |
| 7 | Decision tag differs from the batch |
| 8 | Halt coincides with the commit attempt |
| 9 | Batch sequence differs from the current currency cursor |
| 10 | Currency sequence exhausted |

All inputs and exits share `clk`. The default geometry handles five parties and three currencies, with up to seven rows per batch. Reset clears balances, limits, cursors and all held channels. Reconcile outstanding external payment authority before resetting.

## Native FX link and checked waveform

![Three signed FX results reach an exact two-payment plan followed by a single commit](cash-net-waveform.svg)

The native [FX converter](fx_cash_converter.sv) rejects an unavailable route, then translates the selected inputs to +20, −12 and +5 units. The fixture swaps payer/payee for a negative converted amount. The two payment proposals transfer at 275 and 315 ns. The matching decision updates the query balance and sequence at 325 ns.

```sh
make test-cash-net
make CASH_NET_SEED=24497 CASH_NET_GROUPS=139 test-cash-net
make lint-cash-net synth-cash-net formal-cash-net cash-net-waveform
```

The [integer oracle](cash_net_vectors.py) derives net balance by separate payer and beneficiary projections. Three geometries compare every planned payment, policy receipt, terminal disposition and readback, including opposing bank movements, cap shrink with valid reduction, committed-sequence replay, saturation and signed overflow. The [native FX fixture](tb_fx_cash_net_link.sv) checks actual converted cash and both publication edges. The [bounded proof](formal/cash_net.sby) checks exact zero-sum committed balances, held payload stability and state ownership through 17 edges. Default generic synthesis yields 9,536 cells. Device timing and mapped resources remain unmeasured.
