# ITCH reference data and trading status

An FPGA feed handler can continue maintaining resting orders through an operational halt or even a malformed administrative message. A quote engine may still need to suppress new order decisions until it can establish the venue and symbol state for the same feed epoch. The optional `reference_snapshot_market_book` top exposes that state beside the live displayed book. An operator can compare the last native sequence of a directory record, trading action, Reg SHO update or market-center halt against a feed capture.

The enabled decoder recognizes six administrative types on the same raw MoldUDP64 packet inputs used by the order book. A/B duplicates and recovered messages traverse the receiver's existing order and sequence checks before either consumer sees them. The project uses the cited TotalView layout for `S/R/H/Y/W` and the Nasdaq, BX and PSX `h` profile. [Nasdaq TotalView-ITCH 5.0, sections 4.1, 4.2.1–4.2.3 and 4.2.5](https://www.nasdaqtrader.com/content/technicalsupport/specifications/dataproducts/NQTVITCHSpecification_5.0.pdf), [Nasdaq Operational Halt notice](https://www.nasdaqtrader.com/TraderNews.aspx?id=dtn2018-3), [BX TotalView-ITCH wire specification](https://www.nasdaqtrader.com/content/technicalsupport/specifications/dataproducts/BXTVITCHSpecification.pdf)

| Type | Bytes | Reference state |
|---|---:|---|
| `S` | 12 | System phase `O, S, Q, M, E, C` and its sequence |
| `R` | 39 | Eight byte padded symbol and exact 20 byte directory suffix |
| `H` | 25 | Trading state `H/P/Q/T`, reserved byte and four byte opaque reason |
| `Y` | 20 | Reg SHO action `0/1/2` and its sequence |
| `h` | 21 | Market center `Q/B/X` and halt/lift `H/T`, independently per center |
| `W` | 12 | Market-wide circuit breaker breach level `1/2/3` and its sequence |

Validation covers exact message shape, stock versus global locate, space-padded stock fields and the policy enums. It checks the directory round-lots-only and authenticity flags while retaining other directory bytes for host interpretation. A recognized reference event sets normalized result `3` and retains the common locate, tracking and timestamp. Stock lives in its normal position. Event bits `[367:208]` hold the reference suffix in network order, left-justified with zeros. For stock messages the suffix starts at wire byte 19. For `S/W` it starts at byte 11. The displayed-book receipt for these messages is `NON_BOOK` with a zero order reference. The original `snapshot_market_book` top retains its public ports and administrative decoding defaults.

## State ownership and lookup

Each slot has its own bounded locate-to-symbol directory. Its epoch and exclusive next-sequence cursor initialize on the same accepted restore commit that publishes the physical book. That edge also clears the selected slot's reference table, last observed system phase, breaker and first-fault latch. The following routed events rebuild reference state in sequence. This includes deltas buffered during the cutover. The MSN1 restore image supplies displayed orders, so a mid-session rebuild needs fresh administrative traffic and will initially return unknown or incomplete metadata.

An early `H`, `Y`, or `h` can precede `R`. Each independent update preserves the other fields. A locate that changes symbol, or a known symbol that appears on a second locate, latches a reference identity fault. Storing an additional subscribed symbol in a full table latches a capacity fault. Invalid reference wire data latches a wire fault. These are sticky for one epoch and leave the order table and peer slots available. Fresh reference responses fail closed when the route or book becomes unavailable, and while the selected slot drains its buffered cutover deltas. The reference observer has no ready signal on the event path.

`REFERENCE_ENTRIES` sizes each slot. The default bounded unfiltered mode is useful with a small input universe or a capture reduced to a subset of instruments. For a full venue feed, set bit `slot` in `REFERENCE_FILTER_SLOTS` and pack the watched locate values into `REFERENCE_LOCATES[16*(slot*REFERENCE_ENTRIES+index) +: 16]`. Zero entries are unused. The filtered slot advances over valid out-of-subscription records without allocating entries and continues to observe global events. A conflicting alias of an already watched symbol or a malformed reference record still invalidates the slot. Program the list for the venue session's locate assignments.

Drive `ref_lookup_*` with a tag, slot, expected epoch, positive locate and requested market center. The request snapshots pre-edge state. `ref_query_*` holds the full response through backpressure. Check the response tag and epoch before consuming a delayed packet after a cutover.

| Status | Meaning |
|---:|---|
| 0 | A current row exists. Present bits may indicate partial reference data. |
| 1 | The selected locate has no observed row. Global phase and breach state are still visible. |
| 2 | The selected slot has no published epoch. |
| 3 | The native book or route is unavailable. |
| 4 | A reference fault is latched. Codes 1, 2, 3, 4 mean wire, symbol identity, capacity and continuity. |
| 5 | Invalid slot, locate or market center. |
| 6 | The requested epoch differs from the slot epoch. |
| 7 | The locate lies outside the slot's configured watchlist. |

`ref_query_present[2:0]` are Reg SHO, Trading Action and Directory. Halt masks use bit positions 0 for Nasdaq, 1 for BX and 2 for PSX. Each center's exact update sequence occupies that center's 64-bit slice of `ref_query_halt_sequences`. `ref_query_halt_observed` distinguishes explicit venue updates from the inferred initial baseline, including a genuine update at sequence zero. For a slot that observes Start of Messages `O` as its first sequenced event, an untouched center starts known clear under this project's complete-feed policy. In a partial epoch the center stays unknown until an explicit `h` update. Reg SHO state and raw trading action reason are reported separately.

`ref_query_regular_eligible` is a conservative regular-session hint. It requires a published healthy book and the requested epoch, production authenticity, trading action `T`, system phase `Q`, a known clear selected center and no observed `W` breach. A breaker veto remains until epoch replacement. This signal supplies market-data context. Exchange order eligibility and short-sale restrictions require downstream rules and controls.

## Measured waveforms

The native fixture builds raw ITCH packets independently of the decoder, runs both feed ingress lanes and compares the normalized records, order receipts and reference responses against Python models. The diagrams below render the same VCD used for its audit.

![Measured native ITCH halt status and continued book receipts](reference-status-halt.svg)

At approximately 4.33 μs the sink holds a response while Nasdaq and BX halt records arrive. Its captured eligibility stays stable while an execution takes the book from 45 shares to 37. The later selected-center queries show the same halt mask with different answers for Nasdaq, BX and PSX.

![Measured physical book publication and reference epoch transition](reference-status-cutover.svg)

The selected slot queues four records under its fence, including an order cancel. Publish starts epoch 2, then drains the new records contiguously. A query during replay receives status 3. A query using epoch 1 receives status 6 and the displayed book reflects 23 shares after the cancel.

![Measured reference wire fault isolated from displayed-book mutation](reference-status-isolation.svg)

A short Trading Action record at approximately 12.37 μs changes the fault mask from two slots to all three. The displayed books stay available. The following native Add receives an ordinary applied receipt and returns 13 shares while the reference query reports a wire fault.

```sh
make test-reference lint-reference synth-reference formal-reference waveform-reference
```

The formal job checks 14 bounded steps over independent filtered and unfiltered two-slot instances, with covers for eligibility, wire, identity and capacity faults. The integrated synthesis target checks generic logic for a two-slot, four-order, four-reference-entry configuration. Placement, routing and FPGA timing depend on implementation geometry.
