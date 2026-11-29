# Visible price-level refill episodes

An internal market-data consumer can use the liquidity observer to separate displayed executions from cancellations and quote moves. For example, after an aggressive order trades through part of the inside bid, a researcher can measure how much displayed quantity returns at that price, how much comes from fresh adds or price moves, and how much execution remains unmatched after a chosen interval. Each response carries the book cursor so the measurement can be joined to the accepted feed. The measurement covers displayed order changes. Participant identity, iceberg size and future fill probability require additional evidence.

```mermaid
flowchart LR
    M["Normalized MBO update"] --> N["Native market validation and book write"]
    N --> Q["Existing quote publisher"]
    N --> W["Exact pre/post level witness"]
    W --> G["Epoch, sequence and atomic leg checks"]
    G --> L["Independent level depth and count"]
    G --> E["Depletion and refill episode"]
    T["Observation tick"] --> E
    L --> R["Tagged elastic query result"]
    E --> R
    classDef native fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef ledger fill:#dcfce7,stroke:#16a34a,color:#052e16
    classDef result fill:#ffedd5,stroke:#ea580c,color:#431407
    class M,N,Q,W native
    class G,L,E ledger
    class T,R result
```

## Native witness and validated level ownership

Instantiate `market_state_quote_engine_core` for the optional `o_level_flow` output. It uses the same MBO table and quote publisher as the original `market_state_quote_engine`. The original top remains available with its existing ports. Connect `o_feed_commit` and `o_feed_epoch` with the original accepted instrument, operation and sequence, and feed `o_level_flow` into `x_flow`. Connect native `o_live` and `o_epoch` to the observer context. The observer has no ready feedback into the native datapath. A blocked query can retain its result while market, quote and timer activity continues. [Witness-producing book](market_mbo_book_core.sv) · [Native top](market_state_quote_engine_core.sv) · [Observer](market_liquidity_observer.sv)

A leg describes a single side and price. It carries, from most to least significant field, `valid`, `side`, `price`, `before_depth`, `after_depth`, `before_count`, `after_count`, `removed` and `added`. Leg zero occupies the low slice. The second slice is zero unless a replace moves price. Use side zero for bids and one for asks. Depth and gross quantity values come from the same native write arithmetic that updates the table.

| Accepted command | Witness shape |
| --- | --- |
| Add or snapshot add | One destination leg. Gross addition is the new order size. |
| Execute, cancel or delete | One source leg. Gross removal is the reduction or the full remaining size. |
| Same-price replace | One leg with old size removed and new size added. The visible order count is held. |
| Cross-price replace | Source removal and destination addition in the same word. Both legs carry the original side. |
| Snapshot begin/end or heartbeat | Accepted sequence with an all-zero level word. |
| Rejection or unsequenced query | No committed witness. |

The observer checks the full word before changing either level. It validates the operation-specific count transition, quantity conservation, address and per-order quantity bounds, and consistency with both previously observed levels. It accepts changes in exact native sequence order. An unusable witness fences only its observer instrument. A dropped witness becomes detectable on the next acknowledged sequence for that instrument. A native gap, watchdog or epoch change also closes the corresponding query gate. [Field widths](market_liquidity_fields.svh)

Give each simultaneous native/observer reset a fresh nonzero `run_identity`. The observer latches the first nonzero value until reset. A valid snapshot begin clears that instrument’s depth and records, and assigns a new nonwrapping generation. Observation starts after the accepted snapshot end. Native epochs may wrap. The observer still distinguishes two instances of the same epoch by generation and fences at generation exhaustion until reset. `lost_witnesses` is a saturating count of observed invalid taps and bad bank addresses.

## Measuring the visible episode

The first accepted execute at a level opens an episode with one fixed window of `WINDOW_TICKS` pulses. Further executions at that level add to the outstanding quantity. Adds and positive replacement growth reduce that quantity up to the remaining debt. An inbound cross-price replacement is replacement growth at its destination. A same-price replacement contributes only its positive net size increase to refill. Its paired old/new size, up to the smaller gross leg, is separately reported as requeued quantity. Cancellations and deletions add to cancellation volume. Moves away and shrinking replacements add to movement-away volume. The opening and lowest displayed depths describe the observed net level path. [Episode arithmetic](market_refill_episode.sv)

The tick accompanying the first execution starts at age zero. A later tick increments age. A same-edge update at the deadline is included before closing. A complete refill wins over expiration if both occur on that edge. The window is fixed from the first trade, even if a new trade extends the outstanding amount. New refill after expiration belongs to later observations. Pulses can be shared across instruments and can be driven separately from the native watchdog.

| Reason | Stored result |
| ---: | --- |
| 0 | No record of the requested kind for this level and generation |
| 1 | Open record with the observed age, cursor and quantities |
| 2 | Closed after the executed quantity was fully replenished |
| 3 | Closed at the deadline with unfilled execution |
| 4 | Closed on arithmetic overflow. Volume fields retain the exact prefix before the first unrepresentable operation. Closing age and cursor identify the excluded edge. |

The default tracks two instruments, sixteen ticks per side and an eight-pulse window. Each level retains one open and one most recent closed record. Opening another episode preserves the last closed record until it is replaced by a later closure. Set `VOLUME_W` at least as wide as `QTY_W`. The native book continues when an episode overflows. The total fills are the sum of fresh and replacement refill. Subtract that sum from executed volume to obtain unfilled execution.

## Query interface

Requests identify instrument, side, tick price, run, native epoch, generation and requester tag. Set `q_last` to read the most recent closed record or clear it for the open record. A generation of zero reads the current generation with the requested run and native epoch still checked. Use an exact generation when replaying a previously captured query. A request samples pre-edge values, including when it coincides with a new native execution. An offered response retains those values until `m_ready` transfers it. [Native timing fixture](tb_market_liquidity_native.sv)

The response is packed from most to least significant field as status, instrument, observed run, observed epoch, current generation, tag, side, price, last selector, last accepted native sequence, current depth, order count and episode record. The record contains reason, first and last sequences, age, opening and minimum depth, executed, fresh refill, replacement refill, cancelled, moved-away and requeued totals. For a timed close, the last sequence is the latest accepted native cursor at the closing edge. A last-record query returns the *current* level depth and count alongside the earlier closed episode.

| Query status | Result |
| ---: | --- |
| 0 | Valid price-level view |
| 1 | Invalid instrument or price |
| 2 | Wrong run identity |
| 3 | Native or observer unavailable |
| 4 | Wrong native epoch |
| 5 | Wrong observer generation |

Unavailable or failed queries return zero depth, count and episode fields. `synchronized_books` reports current applicability independently of an already sampled response. Reset flushes pending responses, observed generations and counters.

## Verification and waveform

```sh
make liquidity-test liquidity-lint liquidity-synth liquidity-formal liquidity-waveform
make LIQUIDITY_SEED=1969 LIQUIDITY_EVENTS=350 liquidity-test
```

The differential checker rebuilds each level from independent order dictionaries before and after every accepted mutation. Its episode model replays per-level event lists, then compares the complete native witness, acceptance and observer query on each edge. One-, two- and three-instrument profiles test singleton and non-power-of-two geometries, modulo sequence and epoch rollover, a stalled reply across timer closure, a simultaneous read and write, reset and generation exhaustion. Fault injection alters the second leg of an otherwise native-valid replacement and separately suppresses a committed heartbeat. Formal checks exercise prefix preservation through overflow, bounded debt/expiry accounting, atomic level writes, independent generation fencing and retained queries. The generic netlist is checked for structural consistency. A target FPGA implementation and timing analysis are needed to establish operating frequency. [Reference checker](market_liquidity_verify.py) · [Formal tasks](formal/liquidity.sby)

![Native executions, a paired price move and separate fresh and replacement refill](liquidity-refill.svg)

At 325 ns, a 12-share execution at price 2 reduces depth from 60 to 48. A same-price replace at 365 ns records 40 requeued shares and credits only three shares of replacement growth. At 385 ns, a cross-price replace removes the remaining six displayed shares of its order at price 2 and adds twelve at price 3. That destination credits six shares to its independent execution episode. The add at the deadline closes the price-2 episode with nine fresh shares and three replacement shares.

![A held query survives timer closure and corrupt witness fencing stays local](liquidity-fencing.svg)

The query sink holds an open episode from 475 to 520 ns while native cancellation and observation pulses progress. A later read reports timeout. At 545 ns, the observer rejects a deliberately corrupted second leg while the native book still commits. The observer mask drops only instrument zero, and instrument one still returns live data. A native snapshot reopens zero before the test drops a heartbeat and proves that the following sequence re-fences it.
