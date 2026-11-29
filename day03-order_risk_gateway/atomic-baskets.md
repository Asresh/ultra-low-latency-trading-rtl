# Atomic basket reservations

A trading desk can preflight a quoted instrument and its hedge together under a shared portfolio budget. If the hedge would cross the firm cap after the quoted order is reserved, the entire admission can be declined. If the batch is approved, every member has an ordinary native generation and can later reconcile fills and cancels through the live gateway.

The optional basket top uses two contexts of the actual native portfolio gateway. It copies the live ledger into a private context, applies the uploaded NEW requests there, and waits for an explicit decision. A matching COMMIT selects the fully evaluated context on one rising edge. The existing per-key, account, and firm risk checks establish the same result they would reach while evaluating the ordered requests against an isolated portfolio. A denied or aborted batch leaves the chosen context and its generations in place.

```mermaid
flowchart LR
    O["Ordinary policy, controls and orders"] --> G["Retained ingress and quiescence fence"]
    G --> A["Currently selected portfolio context"]
    U["Ordered basket rows"] --> B["Private basket buffer"]
    A -->|Copy selected native context| C["Scratch portfolio context"]
    B -->|Apply real native NEW requests| C
    C --> P["Prepared projected firm exposure"]
    P --> D["Matching COMMIT or ABORT"]
    D -->|Commit edge| X["Select prepared context"]
    D --> R["Terminal verdict"]
    X --> R
    R --> M["Committed native member receipts"]
    classDef ordinary fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef private fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    classDef control fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef visible fill:#dcfce7,stroke:#15803d,color:#052e16
    class O,G,A ordinary
    class U,B,C private
    class P,D,R control
    class X,M visible
```

## Transaction contract

All channels use the portfolio gateway clock and transfer when valid and ready are both high at a rising edge. The optional top retains ordinary native behavior and packs its ordinary command and result ports for convenient routing. The original order and portfolio module interfaces are available for deployments that do not need basket reservations. [Basket controller](risk_basket_gateway.sv) · [Native port packing](risk_basket_lane.sv) · [Clonable portfolio context](risk_portfolio_context.sv)

| Channel | Fields and behavior |
| --- | --- |
| START | An increasing positive identity, expected firm epoch and member count from one through `MAX_LEGS`. Each accepted higher ID consumes that identity, including a malformed count. Reset starts a new identity interval. |
| ROW | Echo identity, give the next zero-based index and set last on the declared final row. Pack the native tag, account, instrument, sell, slot, price and quantity. The gateway supplies NEW, zero generation and zero event, then lets the native core validate the request. A foreign ID is counted and leaves the upload open. |
| PREPARED | Identity, count, accepted firm epoch and final projected firm gross, turnover and open-order count. This stable receipt describes the private context. |
| DECISION | Echo the prepared ID and assert commit to publish, or deassert commit to abort. The port opens after PREPARED transfers. A foreign ID leaves the transaction pending. |
| DONE | Identity, status, observed live epoch, number of members checked, and the failing native status and portfolio reason if applicable. |
| MEMBER | Committed identity, zero-based member index, last and the complete native portfolio receipt for that member. The receipt includes the returned generation and post-member exposure. The final member reflects the prepared firm exposure. |

Ordinary order, policy and control ingress can accept commands during upload. The final valid row closes admission after its transfer. Any previously accepted commands and their ordinary replies drain into their respective sinks before the context copy begins. An intervening epoch change therefore invalidates an older START. The selected context stays fenced through the decision, DONE and all committed member transfers. Malformed uploads return while ordinary admission remains open. Ready and valid payloads hold until transfer, including an already offered PREPARED when a halt arrives.

The scratch copy transfers one bounded state row per clock. It covers per-key admission policy, open and executed notional, live orders, generation tombstones, slot mirrors, per-account and firm limits, gross, turnover, order counts, epoch and halt. Three elastic one-entry ingress queues preserve ordinary offers while the context drains. Native priority among pending policy, portfolio control and order work is preserved at the gateway. The private bank holds preliminary reservations. A context interrupted during copy stays ineligible for commands until a complete copy replaces it. The public pointer can move only on an accepted matching COMMIT while the live halt check permits admission. A halt at that edge wins and leaves the prior bank selected. A halt after publication remains visible to the ordinary risk and venue-routing logic.

A native denial reports the number of requests evaluated through the first failing member. Its native and portfolio reasons identify the failing risk check. A malformed native successful response is rejected if its identity, epoch or returned live-order shape disagrees. The scratch path may consume generations during preview. Only the named COMMIT publishes those generations. For market execution, the downstream adapter makes its own venue acceptance decisions from the committed member stream and the existing live halt check.

| Status | Meaning |
| ---: | --- |
| 0 | All reservations published on the decision edge |
| 1 | Zero, repeated or decreasing identity |
| 2 | Member count outside bounds |
| 3 | Wrong row index or terminal flag |
| 4 | Live portfolio epoch differs after draining |
| 5 | A native or portfolio admission check denied a member |
| 6 | Halt before the publication edge |
| 7 | Matching operator decision chose abort |
| 8 | Scratch receipt failed identity or successful-row checks |

The controller waits for a complete upload while ordinary admissions remain available. After sealing, the ordinary and basket sinks must drain their pending replies. A controller that prepares a batch should provide a decision independently of the fenced ordinary command path. The halt input can terminate a prepared batch once its held PREPARED transfers. The shared reset clears both native contexts, all queues and any remaining member receipts.

Default geometry allows four members and uses the original portfolio dimensions. Context copy takes `2*KEYS + 2*ORDER_SLOTS + NUM_ACCOUNTS + 3` clocks after quiescence, with `KEYS=2^(ACCOUNT_W+INSTRUMENT_W+1)`. The architecture trades two small context memories and serial copy time for atomic visibility. The RTL synthesizes generically. Device memory mapping and achieved clock depend on the target.

## Verify

```sh
make test-basket lint-basket synth-basket formal-basket basket-waveform
```

The worked simulation verifies a second-leg firm denial after a successful private first leg, an explicit abort, and a later successful two-leg commit. It then uses ordinary FILL, CANCEL and SNAPSHOT traffic to verify the imported slot generations and turnover. Three geometries compare exact ordinary, prepared, terminal and member receipts against a Python model that deep-copies the entire logical order and portfolio state. Fault cases cover wrong epoch after a held upload, foreign inputs, malformed rows, rejected receipts, and halt on the matched decision edge. [Independent oracle](basket_verify.py) · [Native testbench](tb_risk_basket_gateway.sv) · [Bounded protocol proof](formal/basket.sby)

![Checked simulation of a delayed prepare and atomic reservation pointer flip](basket-waveform.svg)

At 2,855 ns the last basket row closes ordinary admission. The earlier ordinary reply transfers at 2,995 ns, and the clone begins at 3,005 ns. The two native NEWs bring prospective firm gross from 80 to 110. PREPARED appears at 3,965 ns. The first foreign decision leaves the selected context in place. At 4,145 ns the matching COMMIT selects the evaluated context and offers DONE. The member stream begins after the DONE handshake at 4,205 ns, and the last transfers at 4,315 ns.
