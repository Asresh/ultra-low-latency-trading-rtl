# Fractional cash carry

`cash_carry_quantizer` accepts signed cash events in fixed-point raw units and returns whole-unit changes. For one account, the committed whole-unit changes sum to the exact cash total rounded once to nearest even. Credits and debits can interleave, including across zero.

An order gateway can use this path for a ledger that accumulates fractional cash across partial fills. For a fill priced at half a cash unit, independently rounded cash can be zero on every fill. The carry stream retains the fraction and emits a unit when the cumulative rounded total changes. Feed it the raw price–quantity product or a fee-adjusted raw amount once all values share the same scale. Positive debits and negative credits are one possible accounting convention.

```mermaid
flowchart LR
    A["Raw signed cash · account · epoch · sequence"] --> G["Validate account and exact next sequence"]
    G --> X["Add saved fractional residual"]
    X --> D["Arithmetic floor and low-bit remainder"]
    S["Saved cumulative parity"] --> T["Resolve halfway case"]
    D --> T
    T --> O["Held whole-unit delta and checkpoint"]
    T --> U["Commit the new remainder and parity"]
    U --> S
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef math fill:#fef3c7,stroke:#d97706,color:#422006
    classDef state fill:#dcfce7,stroke:#16a34a,color:#14532d
    class A,G,O input
    class X,D,T math
    class S,U state
```

## Exact carry rule

Let `S = 2^F`, `C` be the exact sum of accepted raw cash, and `Q` its nearest-even whole-unit total. An account stores only the signed residue `R = C - Q*S` and `Q` modulo two. Its residue is always between `-S/2` and `+S/2`, with even parity required at either endpoint.

For the next raw amount `x`, form `z = R + x` at widened precision. Arithmetic right shift gives `k = floor(z/S)`; the low fractional bits give the Euclidean remainder `r` from zero through `S-1`. The new exact total is `(Q+k)*S+r`. Round this value upward from `Q+k` if `r > S/2`, or if `r = S/2` and `Q+k` is odd. Let `u` be that zero-or-one correction.

- Emit whole cash delta `k+u`.
- Save residue `r-u*S`.
- Save prior parity XOR the least significant bit of the delta.

The recurrence keeps the residue small for arbitrarily long streams and applies to both signs. The expected cumulative parity is essential. A raw increment can be a local half-unit while the correct cumulative halfway choice depends on earlier posted whole units. The default uses 64-bit raw cash and eight fractional bits. The signed residue has `F+1` bits and the signed delta has `RAW_W-F+1` bits.

## Account protocol

All ports share the native clock and synchronous reset. Commands transfer on `s_valid && s_ready`. A successful mutation commits at that edge and stores a response. A stalled response holds all fields and otherwise blocks new commands. Consumption or replacement of the response is independent of the committed account state.

| Opcode | Required input and effect |
| ---: | --- |
| 0, OPEN | An inactive account and a strictly higher positive epoch. Install the supplied initial sequence with zero residue and even parity. |
| 1, POST | An active account, matching positive epoch, exact expected sequence and signed raw cash. Commit one cash delta and advance the expected sequence. |
| 2, READ | The matching positive epoch with request sequence zero. Return current state, including a sealed account. |
| 3, SEAL | The matching active epoch and exact expected sequence. Close the account and return its final checkpoint. |
| 4, RESTORE | An inactive account, a strictly higher positive epoch, new initial sequence, and valid signed seed residue and parity. Resume the arithmetic history in the new incarnation. |

The raw amount is zero on management commands. The seed fields are zero except on RESTORE. The largest sequence can be posted once. That sets the exhausted bit and leaves the reported next sequence at the maximum. Further posts reject until the account is sealed and reopened or restored into a higher epoch. Epochs never wrap or repeat for an account between resets.

The response echoes the operation, account and request tag. It carries observed epoch, next sequence, active and exhausted bits, cumulative parity, residue, and signed delta. A successful POST gives the post-edge checkpoint. A rejected operation reports the prior state for an existing account and zero delta. Unknown accounts return zero state.

| Status | Meaning |
| ---: | --- |
| 0 | Success |
| 1–3 | Invalid account, unsupported opcode, or invalid fields |
| 4–6 | Stale or nonmonotonic epoch, inactive account, or busy account |
| 7–9 | Sequence mismatch, exhausted sequence, or impossible checkpoint |

Persist the scale, account identity, epoch, sequence, whole-unit ledger, and checkpoint together when the integration needs durable handoff. SEAL linearizes after any earlier accepted POST. RESTORE validates the representable residue/parity combination and preserves future deltas. Any two histories with the same residue and parity differ by an even whole-unit offset, which shifts both rounded endpoints by the same amount. The caller associates the checkpoint with its external account and retains the earlier whole-unit postings. Global reset clears the native account histories and any held reply, so the host reconciles prior accepted operations before resuming.

## Checked waveforms

![Cumulative settlement returns exact changes at positive and negative half units](cash-carry-waveform.svg)

The Q3 example uses eight raw units per whole unit. At 75 ns, adding four raw units to account 0 leaves its whole cash at zero and retains positive residue four. Adding eight at 125 ns reaches cumulative 1.5 and emits +2. Three successive negative-one-unit events then traverse cumulative +0.5, -0.5 and -1.5. Their deltas are -2, 0 and -2. The final +20 raw units cross back above zero and emit +3. Negative waveform values are displayed in two's-complement hex.

![A valid restore preserves arithmetic state and refuses sequence rollover](cash-carry-restore-waveform.svg)

The first incarnation seals at 275 ns. A stale-generation restore and invalid residues are rejected. At 335 ns, epoch 2 restores the saved negative residue and odd parity at sequence 62. Sequence 63 is accepted once at 355 ns, setting exhausted. The next post rejects with status 8.

`make carry-test` compares 16,174 pin-level clocks across four geometries against a Python oracle using unbounded exact sums and `Fraction` ties-to-even rounding. It checks 5,585 posts, 712 signed halfway cases, 598 signed zero crossings, 332 restores and 3,528 held cycles. A direct link bench sends nine shared price/quantity fills to the native notional interface and the carry stream. The exact cumulative settlement is one whole unit. The sum of the independently rounded fill amounts is two.

`make carry-formal` uses independent signed-magnitude shadow totals to check the recurrence, remainder bounds, isolation and held responses over 12 clocks in reduced Q3 and Q1 configurations. `make carry-lint carry-synth` verifies the production top. Default generic synthesis reports 2,680 cells. `make carry-waveform` regenerates both tracked SVGs from the checked Q3 example.
