# Weighted midpoint consensus

The [consensus selector](quote_consensus_selector.sv) samples fresh two-sided venue quotes and an immutable trust vector. It computes weighted midpoint quartiles, identifies venues close enough to the weighted median, and returns a reference only when inliers meet both the distinct-venue and weight requirements. It uses the actual native quote store. A query sees its coherent pre-edge state even when an update transfers on the same clock.

A market-data desk can use this reference as a sanity check for a separately actionable best quote. If venue zero implies 102.0, venue one implies 103.0, and a lower-weight venue implies 162.0, a two-venue quorum around 103.0 can still qualify. If a new event removes the nearby pair or changes which venues meet freshness and spread rules, the circuit reports a missing quorum and retains diagnostic candidates. Consumers can keep inspecting BBO on their own path. The midpoint does not represent available executable liquidity.

```mermaid
flowchart LR
    N["Native venue quote updates"] --> B[("Validated quote store")]
    Q["Instrument, trust weights and filters"] --> S["Pre-edge ready/valid snapshot"]
    B --> S
    S --> F["Fresh two-sided narrow quotes"]
    F --> L["Weighted ranks at 25%, 50%, 75%"]
    L --> M["Classify deviations from the median"]
    M --> D["Enforce independent count and weight quorum"]
    D --> R["Held reference, evidence and policy"]
    classDef book fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef rank fill:#fef3c7,stroke:#a16207,color:#422006
    classDef out fill:#dcfce7,stroke:#15803d,color:#052e16
    class N,B,Q,S book
    class F,L,M rank
    class D,R out
```

## Filtering and exact arithmetic

Use the existing [quote command contract](README.md#interface-rules) to populate or withdraw quotes. Each query carries the venue allow mask, a positive trust weight for each contributing venue, a maximum age, a maximum within-venue spread in ticks, an absolute midpoint deviation in half ticks and the lower limits for inlier count and trust. Lane zero occupies the low bits of the weight bus. An externally managed 16-bit trust policy tag travels with the result. The device does not infer weights from venue behavior.

The selected candidate must be enabled, present, allowed and have a nonzero weight. The freshness limit must be less than half the modular timestamp range. Of the otherwise chosen rows, stale, one-sided, too-wide and eligible masks are disjoint. A locked two-sided quote with positive sizes can qualify. Arrange timestamp wrap discipline when using the original native quote store, which stores the latest modular update tick.

The exact midpoint in half-tick units is `bid + ask`, with enough width to preserve half ticks and simultaneous maximal prices. Sort eligible rows by this value, using the lower venue index for ties. With total trust weight `T`, select the first cumulative weight at or above each of `ceil(T/4)`, `ceil(T/2)`, and `ceil(3*T/4)`. The implementation calculates each candidate's weighted rank in parallel and uses no division beyond power-of-two bit shifts. A threshold exactly on a boundary selects the lower row.

The inlier mask contains eligible venues whose absolute midpoint difference from the median is within the inclusive half-tick tolerance. The result supplies all three quantiles, total eligible weight, inlier count and inlier weight. A qualified reference equals the raw median, with its own status and value. When the quorum fails, the raw quantiles and masks remain available even though the reference value is zero.

| Status | Meaning |
| ---: | --- |
| 0 | Weighted reference qualifies |
| 1 | Instrument outside configured geometry |
| 2 | Maximum age reaches the ambiguous half range |
| 3 | Inlier count outside one through venue count, or minimum inlier weight is zero |
| 4 | No eligible weighted midpoint |
| 5 | Insufficient distinct inlier venues or combined trust weight |

The three elastic stages retain the full snapshot, rank output and response. With an empty pipeline and a ready consumer, a query accepted at edge `n` transfers its result at `n+3`. At steady state it can accept one independent query each cycle. A held response retains the sampled result, and quote updates can continue even if the query pipeline fills. Reset clears pending work and the native store.

## Checked waveform and reproduction

![The held reference keeps its old policy and midpoint while a quote replacement is committed](docs/consensus.svg)

The first weighted query for policy 49 qualifies half-tick reference 206 with inlier mask `0b0011`. At 185 ns policy 56 reaches the held result as a quote replaces on the accepting clock. The already-sampled response stays stable through the stall. A query admitted after that update under policy 79 sees raw median 324 with a single inlier and reports no quorum.

```sh
make test-consensus
make CONSENSUS_SEED=55717 CONSENSUS_CYCLES=2000 test-consensus
make lint-consensus synth-consensus formal-consensus consensus-waveform
```

The [independent oracle](quote_consensus_vectors.py) sorts native quote snapshots by midpoint and evaluates exact cumulative weights without reusing the RTL rank method. It checks every pin, including trust-tag retention, source backpressure, exact boundary ties, one-sided and spread classification, stale half-range, malformed requests, and maximum midpoint. The [formal tasks](quote_consensus.sby) check held response stability, median rank inequalities, inlier containment and successful or rejected qualification through 13 edges. Default generic synthesis gives 12,460 cells. Clock frequency and mapped resource use require measurement on the selected device. [Pin bench](tb_quote_consensus_selector.sv)
