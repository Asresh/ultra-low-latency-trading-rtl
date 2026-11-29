# Day 03 · Order Risk Gateway

**SystemVerilog RTL · Transactional order reservations · Execution reconciliation**

An FPGA order gate reserves exposure before accepting a normalized order. The same engine applies fills, cancellations, venue rejects, and amendments to the reservation throughout its lifetime. A dedicated ledger for each account, instrument, and side tracks open orders, reserved notional, and executed notional. The response FIFO decouples backpressure from commit timing. An optional audit adapter can mirror decisions to an integrity checked 32-bit stream.

## Architecture

```mermaid
flowchart LR
    Request["Order or execution<br/>ready/valid"]
    Lookup["Policy + slot + ledger<br/>registered read"]
    Math["Full-width products<br/>request + release"]
    Commit["Atomic commit<br/>halt and invariant checks"]
    Reply["Two-entry<br/>response FIFO"]
    Gate["Authorization / status"]
    Tap["Optional<br/>audit queue"]
    Frame["RSK1 frame<br/>IEEE CRC-32"]
    Policy[("Account × instrument<br/>× side policy")]
    Store[("Order slots and<br/>exposure ledgers")]
    Request --> Lookup --> Math --> Commit --> Reply --> Gate
    Policy -. read .-> Lookup
    Store -. read .-> Lookup
    Commit -. update .-> Store
    Reply --> Tap --> Frame
    classDef datapath fill:#dbeafe,stroke:#1d4ed8,color:#172554
    classDef memory fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef authorize fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef audit fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    class Request,Lookup,Math,Reply datapath
    class Policy,Store memory
    class Commit,Gate authorize
    class Tap,Frame audit
```

An input transfers at rising edge `n`. The engine captures the table reads at `n+1`, the full-width products at `n+2`, and commits into the response FIFO at `n+3`. With an empty response FIFO, `m_valid` appears immediately after `n+3` and the earliest transfer is `n+4`. The initiation interval is four clocks with space in the FIFO. The engine accepts a request only when it can reserve a response entry. A full FIFO can accept a new request on the same edge as a response dequeue. A stalled head may delay visibility of a later reply. It cannot delay or repeat a committed state update.

A single in-flight operation gives all keys a total commit order. In particular, the next operation on a slot or risk key sees the previous commit with no forwarding guess. Both slot and ledger writes happen on the same edge. Rejected operations leave those tables unchanged, including when a fault also latches the halt.

### Order lifecycle

```mermaid
flowchart LR
    Free["Free slot<br/>prior generation retained"]
    Open["Live order<br/>leaves + reserved notional"]
    Complete["Closed tombstone<br/>zero leaves and reserve"]
    First["NEW<br/>generation increments"]
    Fill["FILL<br/>release at limit, book at execution"]
    Finish["CANCEL, unfilled REJECT<br/>or final FILL"]
    Free --> First --> Open
    Open --> Fill --> Open
    Open -->|"AMEND replaces leaves and price"| Open
    Open --> Finish --> Complete
    Complete -->|"next valid NEW"| First
    classDef free fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
    classDef live fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef transition fill:#fef3c7,stroke:#a16207,color:#422006
    classDef terminal fill:#f1f5f9,stroke:#475569,color:#0f172a
    class Free free
    class Open live
    class First,Fill,Finish transition
    class Complete terminal
```

The upstream adapter selects a free slot. `NEW` takes zero generation and event inputs and returns the new generation with event sequence zero. Subsequent operations reference the same owner key and generation. The first event uses sequence one and each accepted event increases it by one. A failed operation does not consume a sequence value. A full-width generation counter retires that slot until reset. A full-width event value is reserved for a terminal event, so an order can still close when its sequence space runs low.

| `s_op` | Operation | Required payload and effects |
| --- | --- | --- |
| 0 | `NEW` | Positive limit price and quantity. Apply policy and halt. Create a fresh slot generation and reserve `limit_price × qty`. |
| 1 | `FILL` | Positive execution price and incremental quantity up to leaves. Release `limit_price × fill_qty` and add `execution_price × fill_qty` to executed notional. Zero remaining leaves closes the slot. |
| 2 | `CANCEL` | Zero price and quantity. Close the order and release the entire remaining reservation. |
| 3 | `REJECT` | Zero price and quantity. Close an order with no recorded fill. Use cancel for a partially filled order that will not continue. |
| 4 | `AMEND` | Positive new limit price and **new remaining quantity**. Apply policy to the replacement and resulting aggregate amount. Keep the same generation and prior fill history. |
| 5 | `SNAPSHOT` | Validate key and slot indices and return current metrics without a write. The other request fields are ignored. |

For a live order, `reserved = limit_price × leaves`. Open notional for a key is the sum of its live reservations. The two full-width products preserve every bit of the price and quantity operands. Admissions compare an extended sum with a fixed-width ceiling before storing it. Execution accumulation similarly checks its carry bit. A reported fill always reconciles its actual positive execution price. Its reservation releases at the order limit, and its execution value can differ from the release.

## Interfaces

**Full design top** `hft_order_risk_gateway` in [hft_order_risk_gateway.sv](hft_order_risk_gateway.sv). The synthesizable sources appear in [rtl.f](rtl.f). The optional [audit tap](risk_audit_tap.sv) and [serializer](risk_audit_serializer.sv) have separate top modules. The main testbench connects all three.

All interfaces share `clk`. The rising edge transfers a channel when its valid and ready signals are both high. The producer holds valid and payload through a stall. Default parameters are two accounts, two instruments, eight global order slots, a 24-bit price, a 16-bit quantity, a 16-bit tag, an 8-bit generation, and a 12-bit event sequence. These dimensions are compile-time parameters and must be positive integers. Price and quantity use unsigned integer units selected by the application.

| Parameter or width | Rule |
| --- | --- |
| `NUM_ACCOUNTS`, `NUM_INSTRUMENTS`, `ORDER_SLOTS` | Address counts. Each index width is `max(1, ceil(log2(count)))`. Unused encodings reject. |
| `TAG_W`, `GEN_W`, `EVENT_W` | Caller tag, slot generation, and per-order event sequence widths. Tags are echoed. |
| `PRICE_W`, `QTY_W`, `NOTIONAL_W` | Price, quantity, and sum of the two widths. Both open and executed notional use `NOTIONAL_W`. |
| `COUNT_W` | `ceil(log2(ORDER_SLOTS+1))`. Counts live orders per key. |

| Port group | Contract |
| --- | --- |
| `rst`, `halt_req`, `halted` | Active-high synchronous reset and sticky admission halt. Level `halt_req` applies on the commit edge itself. |
| `cfg_valid`, `cfg_ready`, `cfg_account`, `cfg_instrument`, `cfg_sell` | Configuration write. Holding configuration valid blocks new input while pending operations and their responses drain. Side 0 is buy, side 1 is sell. |
| `cfg_enable`, `cfg_min_price`, `cfg_max_price`, `cfg_max_order_qty`, `cfg_max_open_notional`, `cfg_max_open_orders` | Inclusive admission caps for one risk key. A disabled or malformed policy disarms that key. An out-of-range key leaves every policy unchanged. |
| `s_valid`, `s_ready`, `s_op`, `s_tag`, `s_account`, `s_instrument`, `s_sell`, `s_slot`, `s_generation`, `s_event_seq`, `s_price`, `s_qty` | Normalized request or execution notification. A reconciliation command includes the original owner key. |
| `m_valid`, `m_ready`, `m_op`, `m_tag`, `m_account`, `m_instrument`, `m_sell`, `m_slot`, `m_code` | Ordered response. Gate outgoing order actions on transferred `NEW` or `AMEND` responses with status 0. Other status 0 responses acknowledge operations or reads. |
| `m_generation`, `m_event_seq`, `m_slot_live`, `m_leaves`, `m_limit_price`, `m_reserved` | Slot view after the decision for its current owner. Unused and other-owner slots return zero in these fields. Closed slots preserve generation, last accepted sequence, and limit price until reuse. |
| `m_open_notional`, `m_executed_notional`, `m_open_orders` | Ledger after the decision for the requested key. An invalid key returns zero in all three fields. |

A policy is active when enabled, the minimum price is positive and at most the maximum, quantity and notional caps are nonzero, and the open-order cap is in `1..ORDER_SLOTS`. Policy writes keep existing reservations. Lowering caps affects later admissions. Reconciliation continues when policy is disabled or the halt is latched.

The first applicable rejection wins. Invalid operation, address, and payload fields are checked before slot state. Admission then checks halt, policy, quantity, price, open notional, and open count. A partial fill on the final event sequence is rejected before checking its proposed executed notional. A fault on a reconciliation request returns a diagnostic and latches the admission halt.

| Code | Status | Meaning |
| ---: | --- | --- |
| 0 | `OK` | Operation applied or snapshot completed. |
| 1 | `BAD_OP` | Reserved operation code. |
| 2 | `BAD_KEY` | Account or instrument index is out of range. |
| 3 | `BAD_SLOT` | Slot index is out of range. |
| 4 | `BAD_FIELDS` | Operation uses illegal generation, sequence, price, or quantity fields. |
| 5 | `SLOT_BUSY` | The requested NEW slot is already live. |
| 6 | `GENERATION_EXHAUSTED` | Reusing this slot would wrap its generation. |
| 7 | `NOT_LIVE` | Reconciliation references a slot without a live order. |
| 8 | `WRONG_OWNER` | A live slot belongs to another key. |
| 9 | `STALE_GENERATION` | Event handle generation does not match the active slot. |
| 10 | `EVENT_SEQUENCE` | The event is duplicate, late, or skips the next sequence. |
| 11 | `DISABLED` | No active admission policy. |
| 12 | `QTY_LIMIT` | Order quantity exceeds its cap. |
| 13 | `PRICE_LIMIT` | Order price falls outside its collar. |
| 14 | `OPEN_NOTIONAL` | Resulting reservation exceeds the key cap. |
| 15 | `OPEN_COUNT` | Resulting live order count exceeds the key cap. |
| 16 | `OVERFILL` | Reported fill quantity exceeds leaves. |
| 17 | `REJECT_AFTER_FILL` | An entry reject follows a recorded fill. |
| 18 | `EXEC_OVERFLOW` | Executed counter would overflow. Synthesized arithmetic fails closed and latches halt. |
| 19 | `HALTED` | Emergency halt prevents this admission or amendment. |
| 20 | `LEDGER_INVARIANT` | Reservation and ledger relation failed. The admission halt latches and no write occurs. |
| 21 | `EVENT_EXHAUSTED` | A nonterminal event would use the last available sequence value. |

### Example

Configure buy key `(account=0, instrument=0, side=0)` with a collar of 10–50, quantity cap 20, open cap 1,000, and count cap 4. A NEW in slot 0 at price 25 and qty 12 returns generation 1 and reserves 300. Fill 5 at price 24 with generation 1 and event sequence 1. The reply reports 7 leaves, 175 reserved, and 120 executed. Then CANCEL with the same generation and sequence 2. Its reply shows zero open notional, zero open orders, and 120 executed. A later NEW on slot 0 returns generation 2. Late events for generation 1 are rejected.

## Audit adapter

`risk_audit_tap` copies primary **transfers** to a bounded observation queue. The default lossless mode pauses the primary stream while the audit queue is full, even on the cycle the sink frees an entry. Best-effort mode leaves primary ready independent of the audit sink and can copy a record into an entry freed on that same cycle. A full best-effort queue counts discarded copies with a saturating counter and a sticky overflow indicator. Host readers can use that counter to detect drops even when the serializer's frame IDs are contiguous.

`risk_audit_serializer` emits one 32-bit word per handshake. The frame begins with `32'h314b5352` (ASCII `RSK1` in little-endian byte lanes), then an 8-bit version and 24-bit payload bit count, a 32-bit wrapping frame ID, and the payload in least-significant-word-first order, padded with zero high bits. The final word is IEEE CRC-32 over the preceding little-endian bytes. A stalled word holds data and both boundary flags. Serializer reset drops a partial frame and starts the next ID at zero.

For [audit_trace.py](audit_trace.py), the testbench packs the reply fields in the order listed by `Decision` in [risk_model.py](risk_model.py). The capture uses one eight-digit hexadecimal word per line. The host verifies CRC, payload width, sequence, and optional expected decisions. It also accepts binary little-endian captures.

## Optional account and firm portfolio limits

Use [risk_portfolio_gateway.sv](risk_portfolio_gateway.sv) when several instruments or sides share one risk budget. It wraps the original order gateway and tracks gross reserved notional, open-order count, and execution turnover across all the keys owned by an account and across the firm. Gross reservation adds both sides without offsetting them. The usage limit compares gross reservation plus execution turnover in the current epoch.

### Where it fits

- **A shared budget across strategy instances.** Account 0 has 100 reserved in buy orders on instrument A and 40 in sell orders on instrument B. Under an account gross cap of 150, a new reservation of 10 meets the cap exactly, while a new reservation of 20 is denied. Each per-key ledger can remain within its own native cap throughout.
- **Independent accounts sharing a firm-wide cap.** If account 0 reserves 140 and account 1 reserves 20, firm gross is 160. An exposure-increasing order for account 1 can meet its own cap and still be blocked by the firm policy. A subsequent cancel frees capacity without consuming execution turnover.
- **Recovery after a limit change.** Lowering the account cap beneath existing exposure leaves live orders intact. A fill or cancel still reconciles at the native gateway. A reduction can proceed through the portfolio checks while new orders and amendments increasing exposure are subject to the lowered ceilings.

The account and overall scopes reflect why aggregate pre-order credit checks matter. Integrators choose a common notional unit, apply any currency conversion upstream, and establish the boundaries of the trading epoch. [SEC market-access risk controls](https://www.sec.gov/files/rules/final/2010/34-63241_0.pdf)

```mermaid
flowchart LR
    Request["Normalized order or execution"] --> Guard["Account and firm projection"]
    Guard -->|"Allowed or native validation required"| Native["Native risk gateway"]
    Guard -->|"Cap denial requests read-only snapshot"| Native
    Native --> Receipt["Ordered receipt"]
    Native -->|"Successful state change"| Mirror["Slot mirror and aggregate ledgers"]
    Mirror --> Guard
    Control["Set caps, read, or advance epoch"] --> Mirror
    classDef in fill:#dbeafe,stroke:#1d4ed8,color:#172554
    classDef state fill:#d1fae5,stroke:#15803d,color:#052e16
    classDef inspect fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    class Request,Control in
    class Guard,Native,Mirror state
    class Receipt inspect
```

### Commands and results

The order input and native policy command retain the field meanings documented above. The separate portfolio control path has ready/valid pins `ctl_valid/ctl_ready` and `ctl_m_valid/ctl_m_ready`. A native policy command takes priority over a portfolio control command, followed by an order request. Only one command may occupy the wrapper at a time. Either stalled response blocks further commands until its handshake. Configuration and epoch commands have a total order relative to orders and executions.

| Control field | Behavior |
| --- | --- |
| `ctl_op=0` | Replace all three check enables and caps for the selected scope. |
| `ctl_op=1` | Capture cap values, gross, turnover, order count, and current epoch for the selected scope. |
| `ctl_op=2` | Advance the firm-wide epoch. The unsigned 32-bit value must strictly increase. This clears turnover in both scopes and keeps all live reservations and configured caps. |
| `ctl_firm / ctl_account` | Select account when firm is 0. Select firm with account field zero when firm is 1. |
| `ctl_mask[2:0]` | Enable usage, order count, and gross checks, respectively. An enabled zero cap permits no positive exposure in that dimension. A disabled dimension reads back zero. |
| `ctl_m_status` | 0 OK, 1 malformed scope, 2 enabled order-count cap out of range, 3 unchanged or decreasing epoch, 4 reserved opcode. |

An exposure-increasing NEW or AMEND is checked only after valid shape, slot ownership, generation, and event sequencing establish it as an admission candidate. The six portfolio checks run account first, then firm. Within each scope, priority is gross, then count, then usage. A portfolio denial returns native-format status 22 and `m_portfolio_reason=1..6` in that order. It obtains the native reply fields with an internal read-only snapshot. A reason of zero means the response followed native semantics, including native reconciliation errors. An already latched halt takes priority. If halt arrives while a denied snapshot is pending, the held decision reports `HALTED`. A native authorization committed before a later halt remains an already committed authorization.

The overlay checks increasing reservation before native per-key admission, so a structurally valid request may return a portfolio cap reason even if it would also cross a native key limit. Any request that passes this overlay still faces native per-key, order-shape, and halt checks. Risk-reducing AMEND reaches native admission. FILL, CANCEL, and REJECT always reach native lifecycle checks. The wrapper changes aggregate state only on a successful mutating native reply. For each reply, `m_native` uses the packed wire field order in `Decision`; the extra ports report updated account and firm totals and the observed epoch. With invalid account encoding, the account fields are zero and the firm fields still show the current scope.

Each native per-key amount has `PRICE_W + QTY_W` bits. Portfolio amount fields add `ceil(log2(ORDER_SLOTS + 2*NUM_ACCOUNTS*NUM_INSTRUMENTS + 1))` bits, bounding the sum of all slot reservations and all cumulative native execution ledgers. Portfolio rollover affects only the derived epoch totals. The legacy gateway retains its per-key cumulative execution guard and generation counters until reset.

In the standalone wrapper, an order handshake at rising edge `n` advances portfolio cap checking at `n+1`, enters the native gateway at `n+2`, and commits there at `n+5`. The wrapper records aggregate state and exposes its receipt after `n+6`. With a ready consumer the earliest receipt transfer is `n+7`. These are simulation cycle positions. The serialized wrapper is intended for integration where account-wide enforcement matters and one command can hold the interface until its result transfers.

### Checked waveform and capture replay

![Portfolio gateway holds a cap rejection and preserves the account reservation](portfolio-waveform.svg)

The NEW at 275 ns reserves 100 (`0x64`). AMEND at 435 ns proposes 200, so its receipt at 495 ns carries reason `0x1` and leaves account and firm gross unchanged. A later reduction bypasses the tightened portfolio cap and the native engine commits gross 80 (`0x50`).

```sh
make test-portfolio-journal
make formal-portfolio
make portfolio-waveform
python3 -B portfolio_journal.py check build/portfolio-narrow/recovery.jsonl
```

The independent oracle recomputes gross from live slot objects. The exact-match test covers **2,692 receipts** across narrow, wide, and singleton geometries, including **5,125** held order-reply cycles and **1,990** held control-reply cycles. It exercises forgotten generations, cumulative turnover past a ceiling, inclusive limit boundaries, rollover with live reservations, and a wide cross-key aggregate that exceeds one native amount. The 15-edge bounded formal run checks stable held replies, ordered accounting bounds, and monotonic epochs. This run uses two accounts and two slots. Generic synthesis and strict Verilator lint run for the portfolio top alongside the original tests.

`portfolio_journal.py seal` replays the simulator's input and observed pin records independently before linking them in a checksummed journal. `snapshot` validates the journal and produces an operator-readable state inventory. `export-stimulus` validates before recreating the complete normalized replay. The regression replays that exported capture through RTL and compares the resulting bytes. Fault tests cover altered receipts, rehashed false outcomes, insertion, tail truncation with a separately supplied terminal digest, and atomic output cleanup. Production recovery still needs an external durable recorder, authenticated checkpoint provenance, and a replay mode whose output is restricted from venue submission.

## Optional supervised venue handoff

[risk_venue_handoff.sv](risk_venue_handoff.sv) adds a separate boundary between reserved risk and venue dispatch. A stalled order that never transfers to the adapter can be revoked and rolled back when its venue lease closes. An order already handed to the adapter keeps its remaining reservation until a matching execution, terminal report, or cancel confirmation arrives. Each cancel attempt carries its own identifier, and retained venue reports can be replayed without double-applying exposure.

- [Venue handoff interfaces, state transitions, and operating example](venue-handoff.md)
- [Independent handoff model](venue_handoff_model.py) and [exact capture comparison](check_venue_handoff.py)
- `make test-handoff lint-handoff synth-handoff formal-handoff handoff-waveform`

## Optional portfolio checkpoint reconciliation

The checkpoint controller compares a live portfolio ledger with a verified journal prefix at a drained transaction boundary. It checks account and firm exposure, epoch and caps, reports exact field differences, and holds later admissions until the result transfers. A gateway operator can run the check before releasing a trading route after replay. [Checkpoint protocol, native gateway fixture and VCD waveform](checkpoint-reconciliation.md)

## Optional atomic basket reservations

The basket gateway applies a group of NEW requests to a private copy of the real portfolio ledger. It publishes the complete reservation state on a matching commit and then exposes ordinary generation-bearing member receipts. A hedge denial leaves the new reservations private and preserves the live portfolio. [Transaction contract, worked trading use case and checked waveform](atomic-baskets.md)

### Versioned portfolio scenario limits

The optional scenario gate evaluates signed multi-instrument projections against a published shock matrix. It exposes exact per-scenario stress, then publishes all candidate positions on an explicit commit with the same policy epoch. [Scenario protocol, hedge example and measured waveform](scenario-risk.md)

### Native drawdown and stale-mark halt

The optional [drawdown guard](drawdown-guard.md) tracks a signed
high-water value and the freshness of an authoritative account mark stream.
A qualified fault can halt a new native admission on its commit edge while
clock-ordered fills and cancellations for existing orders continue.


## Run the original gateway

Use Icarus Verilog and Python 3 for the regression and audit reader. Use Verilator and Yosys for lint and synthesis.

```sh
make test
make lint synth
make test-gate
python3 audit_trace.py check --profile narrow --capture build/narrow/audit.hex --expected build/narrow/expected.txt
```

- The default differential test runs 3,720 checked transactions in each of the 8×8 and 24×16 price-by-quantity profiles. The Python oracle recomputes open exposure by scanning its live orders. RTL maintains its counters incrementally. The test checks deterministic internal commit deadlines and captures every response through the lossless tap and serializer under stalls. It also covers the saturated-ledger case where a partial fill at the terminal sequence is rejected without latching halt or consuming that sequence.
- The protocol bench verifies full-FIFO behavior, configuration priority, a halt on the commit edge, reset during in-flight work, and an injected accounting error. The separate audit tap bench exercises drop saturation, depth-one queue reuse, and simultaneous refill while full.
- The [formal harness](formal/formal_gateway.sv) checks ordered responses, stalled payload stability, reservation consistency, configuration exclusion, and sticky halt for a one-account, one-instrument, one-slot instance with 3-bit prices and quantities. The repository's `make formal` runs the [18-step bounded check and 26-step cover](formal/gateway.sby). The cover goals include a terminal fill after admission, a stale generation reject, a held reply that transfers, and a cancel after halt.
- The netlist regression synthesizes the narrow gateway and feeds it the directed orders plus 100 randomized transactions. The checking path uses the synthesized transaction engine and RTL audit adapters. `make synth` also checks the three independent module tops and saves the generic gate report and gateway JSON in `build/`.
- The vector generator supports `SEED` and `OPERATIONS` Make overrides. The default seed produces all outcomes reachable without fault injection.

## Integration trade-offs

The one-operation engine saves scoreboard and forwarding logic in exchange for lower issue bandwidth than a pipelined multi-bank architecture. Scaling it requires bank arbitration and bypass for simultaneously admitted commands that share a risk key or slot. Stored state uses indexed memory words of explicit widths. Small prototype configurations can map to flip-flops or distributed memory. The synthesis mapping depends on the target and reset strategy.

This design begins at the normalized event boundary. The caller owns symbol mapping, key authorization, slot allocation, replay recovery, and trusted execution sequence assignment. Halt allows the engine to drain reconciliation and blocks newly committed admissions. The sending adapter needs its own halt check if it must suppress authorizations already committed to the response queue. Reset invalidates all policies, orders, ledger, pending work, and replay history, so use it at a reconciled session boundary. Board-level timing, network transport, venue connectivity, and exchange-wide risk remain outside this RTL core.

The [common characterization report](../docs/performance.md) records the comparable default-geometry route, verification scope, and source inventory for all three designs.

## Checked simulation waveform

![Risk gateway · Halt between admission and commit](waveform.svg)

The boundary test admits requests `0x0a` and `0x0b` on the 405 ns and 445 ns rising edges. The first decision commits before halt and holds its `OK` reply (`0x0`) under backpressure. At 470 ns the bench asserts `halt_req` ahead of the second commit. The second reply is `HALTED` (`0x13`), and open orders stays at one. The reply handshakes occur at 495 ns and 515 ns.

Run `make waveform` in this directory to rerun the checked bench and regenerate this cropped SVG. The full VCD is saved under `build/`.
