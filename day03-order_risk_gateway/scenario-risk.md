# Versioned scenario stress gate

A desk can use `risk_scenario_gate` to evaluate a proposed rehedge before writing it to a signed position ledger. Suppose an account plans to add six futures contracts and reduce four units of a correlated instrument. A host-generated stress matrix might include a directional shock, a basis widening, and a price-limit scenario. The gate returns the signed net stress under every scenario and checks the magnitude against that scenario's cap. It keeps the old positions visible until a matching commit. A desk-wide policy refresh that lands before or on the commit edge makes the proposal stale. [Synthesizable top](risk_scenario_gate.sv)

```mermaid
flowchart LR
    H["Account, row count, tag, policy epoch"] --> P["Private proposed positions"]
    R["Signed instrument deltas"] --> P
    L[("Committed positions")] --> P
    S["Shadow caps and shock coefficients"] --> V["Epoch-checked publication"]
    V --> A[("Active policy bank")]
    A --> M["Exact signed dot products"]
    P --> M
    M --> O["Held scores and failure mask"]
    O --> D["Matching explicit decision"]
    V -. "Changes void prepared epoch" .-> D
    D -->| "All pass and epoch still current" | L
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef policy fill:#fef3c7,stroke:#a16207,color:#422006
    classDef native fill:#dcfce7,stroke:#15803d,color:#052e16
    class H,R,P source
    class S,V,A policy
    class L,M,O,D native
```

## Inputs and units

A position and a delta are signed `POS_W`-bit integers. A shock coefficient is a signed `SHOCK_W`-bit result per unit of position. Choose a common scaled integer unit for all shocks in a given row of the matrix. The cap is an unsigned integer in the same output unit. The gate forms an exact signed dot product and compares `abs(stress) <= limit`. Each signed product uses `POS_W + SHOCK_W` bits. The accumulator adds `ceil(log2(INSTRUMENTS + 1))` guard bits. No product or score is rounded during evaluation.

The default instance has three accounts, four instruments, five scenarios and up to six proposal rows. All geometries and data widths are positive. The scalar query indexes one account and instrument. An index outside the configured domain returns invalid and zero. Query data is the currently committed image. A correct commit writes all candidate positions for that account on the same clock.

This optional ledger accepts already normalized position changes. Wire it to a trusted position source with a single writer and reconcile the initial state at start-up. The order reservation and execution paths keep their own state in the [portfolio and basket gateways](README.md). The scenario module can preflight a staged hedge or maintain a dedicated shadow/risk ledger. A system that ties approval to execution must keep those transitions coherent at its adapter.

## Versioned policy publication

Each configuration request carries the expected active epoch and offers a held status with the resulting epoch. All channels use rising-edge ready/valid transfer. The next config request can consume the slot on the same edge the previous receipt transfers. The two banks always have separate ownership. Writes touch only the standby bank. A policy install requires every coefficient and cap to be marked present. The old active bank retains its complete profile and can be reinstalled under the new epoch. Use CLEAR before loading a wholly new policy.

| `cfg_op` | Fields | Effect |
| ---: | --- | --- |
| 0 | scenario, instrument, signed shock | Replace one standby coefficient and mark it present. The cap input is zero. |
| 1 | scenario, unsigned cap | Replace one standby cap and mark it present. Instrument and shock are zero. |
| 2 | all payload fields zero | Publish the complete standby bank and advance the active epoch. |
| 3 | all payload fields zero | Clear the standby completeness masks. The active bank stays usable. |

The status values are 0 success, 1 malformed, 2 stale expected epoch, 3 incomplete bank, and 4 exhausted epoch. A fully used generation stays saturated until reset. New proposals may still use the last published profile. Reset clears both banks' validity and starts the position ledger at zero.

## Proposal and commit timing

1. Transfer BEGIN with a valid account, tag, current policy epoch, and row count from one to `MAX_ROWS`. The gate copies that account's committed positions into a private candidate.
2. Upload exactly that number of instrument/delta rows. The tag and `row_last` must agree with the header. Repeated symbols are permitted and checked in upload order. Each intermediate position must fit the signed width.
3. After a qualification clock, the accumulator evaluates one scenario/instrument pair per clock for exactly `SCENARIOS × INSTRUMENTS` clocks. Policy requests wait through qualification and score accumulation. The output then offers the ordered scores, caps and pass bits under independent backpressure.
4. If any cap fails, the proposal ends with the full failure bitmap. Otherwise, the controller can commit or abort using the exact tag. Configuration is allowed while scores or a decision are pending. A valid policy install on the commit edge wins over the position write. Position reads retain their old values until the transaction commits.

A configuration request wins arbitration with a new BEGIN. A pending configuration receipt can drain while evaluation is in progress. A held score never reads the bank again. The terminal receipt includes the policy epoch captured for that proposal and the failed-scenario bitmap. A malformed row terminates the upload. The sender can observe the terminal response before sending a new BEGIN and should discard any untransferred tail. A prepared transaction with all scores within cap waits for a decision. A timeout policy or operator-initiated abort can be implemented by the controller.

| Terminal code | Meaning |
| ---: | --- |
| 0 | Matching commit installed the full candidate. |
| 1 | Invalid account or declared row count. |
| 2 | No policy has been published. |
| 3 | The proposal's policy epoch is stale. |
| 4 | Row tag, instrument or final marker is invalid. |
| 5 | A proposed position exceeds its signed representation. |
| 6 | At least one stress magnitude exceeds its cap. |
| 7 | The matching controller aborted the prepared candidate. |
| 8 | The decision tag is incorrect. |

## Checked waveform and reproduction

![Stress scores drain before a same-edge policy install and candidate commit](scenario-waveform.svg)

The last five score words for proposal 10 are offered starting at 5,025 ns. All five pass. At 5,235 ns the epoch advances from one to two on the same edge as the controller's commit. The terminal receipt reports status 3 and epoch one. Queries immediately after the receipt still return the old signed positions.

```sh
make test-scenarios
make SCENARIO_SEED=193851 SCENARIO_GROUPS=157 test-scenarios
make lint-scenarios synth-scenarios formal-scenarios scenario-waveform
```

An independent integer matrix oracle checks each score word, terminal receipt and position read for singleton, odd and default matrix geometries. It exercises signed negative stress, a cap rejection, arithmetic overflow, malformed input, policy changes during upload and at commit, held scores and receipts, and epoch exhaustion. The bounded formal tasks check that held records stay stable, evaluation stays on its captured epoch, and positions change only on a qualified commit. The default generic synthesis produced 8,728 cells. Frequency, power and latency in nanoseconds depend on a placed device implementation. [Oracle](scenario_gate_vectors.py) · [Pin bench](tb_risk_scenario_gate.sv) · [Formal tasks](formal/scenarios.sby)
