# Staged displayed order book

A feed operator can use `snapshot_market_book` after packet repair has failed or the local order table has rejected an inconsistent update. The backup snapshot must describe the same receiver slot and carry the first sequence the image has yet to apply. The gateway can continue updating other slots, read the target by order reference or inside price, and tell from the reported epoch and next sequence which part of the feed the answer represents. [Native top](../snapshot_market_book.sv) · [Snapshot protocol](snapshot-cutover.md)

```mermaid
flowchart LR
    W["MoldUDP feeds A and B"] --> N["Native receiver and ITCH decoder"]
    N --> F["Per-slot epoch fence and delta queue"]
    I["MSN1 snapshot rows"] --> V["CRC and canonical order validation"]
    V --> B["Private order bank"]
    F --> A["Active order bank"]
    B -->|"One-clock pointer publish"| A
    A --> O["Reference lookup and best price"]
    F --> H["Route status"]
    A --> H
    H --> O
    classDef wire fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef stage fill:#fce7f3,stroke:#be185d,color:#500724
    classDef live fill:#dcfce7,stroke:#15803d,color:#052e16
    class W,N,F wire
    class I,V,B stage
    class A,O,H live
```

## Snapshot and transport boundary

Each slot has two bounded banks of displayed orders. HEADER and indexed ROW records clear and populate the inactive bank. A key/value pair describes one order. The sink checks the complete CRC again on the restore interface and validates even row count, positive reference/price/shares, ASCII side, zero reserved bits, strictly increasing references, and exact row metadata. It offers a stable `prepared_id` and `prepared_ok`. An owned, well-formed COMMIT flips the active-bank bit, updates epoch and next sequence, and clears any prior order fault. ABORT releases the stage and leaves the old active state available if the transport remains healthy. [Restore receiver](../mold_book_restore.sv)

The native top installs all receiver slots through this interface, including initial empty images. Hold `publish_enable` high for ordinary use. Lower it to pause a pending COMMIT while an external consumer coordinates publication. The selected slot is fenced while COMMIT waits. The native receiver can still buffer exact next-epoch deltas within `DELTAS`. The book consumes those after COMMIT. The target's last already-visible old event may still apply while the slot is fenced. Once the router quarantines a slot, book reads stay unavailable until a successful new cutover. In particular, a sequence gap after a COMMIT offer can still transfer the held COMMIT and change the physical bank, with the bank's availability masked on that same edge. [Cutover coordinator](../mold_snapshot_cutover_core.sv) · [Book datapath](../mold_staged_book.sv)

| Signal | Meaning |
| --- | --- |
| `book_available[slot]` | A published generation is present and the slot has neither transport fencing/quarantine nor a book fault. |
| `book_faulted[slot]` | A semantic or sequence error was latched by the book. A clean publish reopens the slot at the new image cursor. |
| `route_fenced[slot]` | The cutover hides that slot from readout while changing native epoch or waiting for publication. |
| `route_quarantined[slot]` | The cutover has observed a failing epoch installation or a sequence gap that made the selected range unsafe. |
| `stage_error` | First image failure. 0 is clean, 1 is invalid header or geometry, 2 is row metadata, 3 is key format, 4 is value format, 5 is CRC. |
| `unexpected_restore` | Saturating count of unexpected kinds, row alignment/ownership errors and malformed or foreign terminal records on the internal connection. |

Snapshot staging can coexist with active reads and updates because it writes a different bank. Only the selected slot changes banks. Receipt and query interfaces each retain one response during ready deassertion. Reset flushes both channels, abandons staging, clears the per-slot masks and starts a new receiver/epoch interval. A foreign terminal record is counted and leaves the stage owned by the original identity so the matching terminal can still resolve it.

## Decoded order events

The book validates slot, epoch, exact modulo-2⁶⁴ next sequence and the decoder's own in-order indication before applying an event. Each forwarded event gives one receipt with slot, epoch, sequence, raw message type, reference and remaining displayed shares. An accepted replace receipt carries the new reference. An accepted full execution, full cancellation or delete reports zero shares. [Native decoder](../itch_decode.sv) · [Nasdaq TotalView-ITCH 5.0, §§4.3–4.5](https://www.nasdaqtrader.com/content/technicalsupport/specifications/dataproducts/NQTVITCHSpecification_5.0.pdf)

| ITCH operation | Displayed order effect |
| --- | --- |
| `A`, `F` | Insert a new reference with side, locate, display price and size. |
| `E`, `C`, `X` | Subtract the executed or canceled quantity. Reclaim the row at zero. A priced execution leaves the resting price unchanged. |
| `D` | Remove the referenced order. Check the event's locate against stored state. |
| `U` | Replace the old reference with a new one in the same row. Preserve side and locate. Replace the displayed quantity and price. |
| `S R H Y L V W K J h P Q B I N` | Advance the sequence as a recognized non-order message. The upstream decoder supplies the raw type for this skip. |

The table models displayed price and quantity by locate and reference. Symbol strings, MPID attribution, time-and-sales, auctions and trading-halt state belong to separate consumers. The original decoder validates exact lengths of its supported order messages. The allowed non-order types are used only for sequence progression. Their body fields are unparsed. Forward new or vendor-specific type codes only after defining a policy for them.

| Receipt code | Effect |
| ---: | --- |
| 0 | Order update applied and cursor advanced |
| 1 | Recognized non-order event skipped and cursor advanced |
| 2 | Slot has no published snapshot |
| 3 | Slot already blocked by a transport quarantine or an earlier order fault |
| 4 | Slot or epoch mismatch |
| 5 | Consumer cursor, decoder expected sequence or decoder disposition mismatch |
| 6 | Malformed event, unknown type or invalid reference/side field |
| 7 | Existing reference required but absent |
| 8 | Add or replace collided with a live reference |
| 9 | Existing order locate disagrees |
| 10 | Zero/invalid price or quantity, or reduction larger than displayed shares |
| 11 | Insertion would exceed the bounded slot capacity |

Codes 4–11 freeze the live table at the first offending event for a valid seeded slot. Further updates for the faulted slot produce code 3 and preserve its original fault record. Read the first-fault status and sequence through the query port, correct the upstream source if necessary, and reload a checked image at the current native epoch.

## Reference and inside queries

Present a stable `lookup_tag`, slot and mode until `lookup_valid && lookup_ready`. Reference queries select `lookup_reference`. Inside queries select `lookup_locate` and ASCII `lookup_side`. The response echoes tag, slot and mode. Orders at the best bid or ask contribute to its returned share count and order count. A balanced compare-and-sum tree returns the maximum bid or minimum ask, with `32 + ceil(log2(ORDERS))` bits of total to preserve all ties exactly. A successful single-reference query returns count one and the complete displayed order fields. [Inside-price tree](../mold_book_inside.sv)

Readout returns the committed book epoch, next unapplied sequence, total live order count and first local fault. The request samples the pre-edge book. A simultaneous live update or publication becomes visible to a later request. A held reply keeps the as-of state it sampled, including if a newer epoch arrives during its hold. The current `book_available` mask is a separate status. A MoldUDP hole that is still under receiver repair can delay the cursor before the router sees a discontinuity.

| Query code | Result |
| ---: | --- |
| 0 | Order or price level found |
| 1 | Available book with no matching order or level |
| 2 | Slot has no published snapshot |
| 3 | Requested slot is fenced |
| 4 | Route or book is quarantined |
| 5 | Slot or requested side is invalid |

Default geometry is three receiver slots with eight displayed orders and sixteen snapshot rows per slot. `ORDERS` bounds distinct active references. Over-capacity updates freeze the affected book so a caller cannot mistake a truncated view for complete state. This distributed table uses parallel reference comparisons and a balanced inside-price tree. Synthesis verifies elaboration and netlist consistency. A device-specific routed implementation is needed to establish clock frequency and wire throughput at a chosen capacity.

## Reproduce the tests and waveforms

```sh
make test-book
make BOOK_SEED=19377 BOOK_EVENTS=192 test-book
make lint-book synth-book formal-book waveform-book
```

The independent Python oracle keys orders by reference and derives best levels by grouping a copy of the live orders by price. It compares the hardware's decoded event words, every order receipt, each tagged readout, and the physical publication and cutover completion records. Native tests use raw MoldUDP64 payloads over both physical lanes, with duplicate copies, per-slot epoch reuse, a 64-bit sequence wrap, semantic faults and failed restore images. They align a lookup with a real order insertion and hold the response while the new order becomes available. The five-entry and eight-entry profiles include best-price totals exceeding 32 bits. The stage bench separately injects a bad restore CRC, wrong row identity, an old epoch, reset during upload and a foreign COMMIT. Formal checks include 13 bounded steps on the two-slot table and exact combinational evidence for a padded three-order inside-price tree. [Native checker](../staged_book_verify.py) · [Stage fault bench](../tb_mold_book_restore.sv) · [Formal tasks](../formal/staged_book.sby)

![The selected slot is fenced while a peer update and four new-epoch deltas reach the book path](staged-book-cutover.svg)

Slot zero becomes fenced at 1,395 ns. Slot one's decoded receipt can still advance at 1,715 ns. Four target deltas buffer before the physical publish at 2,485 ns. The target receipts appear at 2,505, 2,515, 2,525 and 2,535 ns, covering the sequence values from 2⁶⁴−2 through one. The subsequent inside bid at price 931 contains 45 shares across two references.

![A deliberately injected discontinuity leaves the physically published target unavailable](staged-book-quarantine.svg)

A deliberate sequence fault enters the router at 3,815 ns after the native controller has already offered COMMIT at 3,805 ns. The held COMMIT transfers at 3,845 ns and completion reports delta gap. The availability mask remains at `0b110` as the fence drops and quarantine asserts. A fresh checked image at 3,995 ns makes slot zero available again.
