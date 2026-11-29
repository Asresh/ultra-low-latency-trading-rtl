# Generation-fenced venue quote recovery

A consolidated view can keep quoting from healthy venues after one venue's quote stream loses continuity. `quote_venue_epoch_selector` isolates the faulty venue and accepts a complete cross-instrument recovery image. One bank-select change updates that venue's entire image and its next expected sequence. Peer venues can continue accepting quotes and answering the same BBO query while recovery is open. [Composed top](quote_venue_epoch_selector.sv) · [Native rank engine](quote_bbo.sv)

A market-data adapter can use this after observing a sequence discontinuity or switching venue gateways. Suppose venue zero was the cheaper offer for a symbol and its successor frame arrives with a missing sequence. The result excludes that venue starting on the edge after the gap. The controller requests a current image from the adapter, verifies its identity, and loads every assigned symbol before committing. Queries report which venue epochs they used, so a consumer can carry source provenance with every price. A held quote result keeps its historical identity while the live mask changes.

```mermaid
flowchart LR
    F["Ordered venue events"] --> G["Generation and exact live cursor"]
    G --> B[("Active per-venue bank")]
    G --> Q["Quarantine one venue"]
    S["Canonical full venue image"] --> C["Ordered rows and IEEE CRC-32"]
    C --> T[("Private bank")]
    T -->| "Publish one venue" | B
    B --> N["Native bid and ask reduction"]
    Q --> N
    N --> O["Held tagged BBO and source epochs"]
    classDef ingress fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef recovery fill:#fce7f3,stroke:#be185d,color:#500724
    classDef live fill:#dcfce7,stroke:#15803d,color:#052e16
    class F,G ingress
    class S,C,T,Q recovery
    class B,N,O live
```

## Live commands

All ports use `clk`. A command transfers on `cmd_valid && cmd_ready` at a rising edge and reserves one held acknowledgement. A stalled acknowledgement can drain on the same edge a new command transfers. `cmd_tag` and `cmd_venue` are echoed. The reply also carries the venue's resulting epoch, next expected sequence and tentative row count. Out-of-range venue IDs report zero epoch/count/cursor. The latest health and epoch signals can be monitored separately from these historical replies.

| Opcode | Live effect |
| ---: | --- |
| 4 · QUOTE | Replace both sides for one instrument. A missing side carries zero price and size. At least one side is present and a two-sided update is uncrossed. |
| 5 · DELETE | Clear one instrument's quote. Require all price and size fields to be zero. |
| 6 · HEARTBEAT | Advance the venue cursor without changing any quote or its timestamp. The instrument and quote fields are zero. |
| 7 · FENCE | Fence the venue under its active epoch. Cancel its open image if present. Zero sequence, instrument, quote and CRC fields. |

QUOTE, DELETE and HEARTBEAT require the latest published epoch, a healthy venue, the exact next sequence and zero presence/CRC fields. The sequence is per venue across instruments and advances modulo its width. An exact repeat of the last accepted event returns duplicate without changing the cursor, data, or timestamp. A conflicting repeat or any other unexpected sequence fences that venue; different epochs and malformed commands leave it unchanged. The upstream adapter should report external transport loss explicitly with FENCE when a gap is known before a later event arrives. This core expects a sequenced normalized venue feed, with an adapter emitting HEARTBEAT for known sequence-consuming event types that carry no quote changes.

## Image and provenance

1. BEGIN (opcode 0) identifies the venue, the next epoch and the first expected live sequence after recovery. Other fields are zero. The venue becomes fenced and the shadow bank is cleared. Only one image upload can be open across all venues. Live commands for healthy peers can continue using the same ready/valid input.
2. ROW (opcode 1) enumerates every instrument from zero through `INSTRUMENTS-1`, including known-absent rows. Identify the image by venue and epoch. A present row obeys the same quote rules as QUOTE. An absent row has zero quote fields. Sequence and CRC are zero on rows. The hardware timestamps present rows when their updates transfer.
3. SEAL (opcode 2) identifies the full image by venue and epoch and supplies the CRC. Sequence, instrument and quote fields are zero. A correct full image publishes on one edge and resets last-live-event identity. A wrong CRC leaves the stage open and no quote from it is visible.
4. ABORT (opcode 3) discards the staged image and leaves the venue fenced. Its fields match SEAL with a zero CRC. A new image can retry the same proposed epoch. Once the last representable epoch has published, use a coordinated reset to reopen its epoch space.

To compute the image checksum, use standard reflected IEEE CRC-32 (polynomial `0xEDB88320`, initial raw state all ones, final complement). The header word packs venue, new epoch and next sequence, most significant field first. Each row packs instrument, present bit, bid quantity, ask quantity, bid price and ask price, most significant field first. Zero-pad all records to the common width `ceil(max(header_bits, row_bits) / 8)` bytes and stream each little-endian. CRC binds image identity and normalized quote data. The trusted adapter owns image freshness and source authentication.

| Receipt | Meaning |
| ---: | --- |
| 0 | Accepted |
| 1 | Invalid venue |
| 2 | Invalid live instrument index |
| 3 | Invalid payload shape |
| 4 | Wrong epoch |
| 5 | An image is already open |
| 6 | Required image is absent or incomplete |
| 7 | Image row out of order or outside geometry |
| 8 | CRC mismatch |
| 9 | Venue fenced |
| 10 | Exact retry of the last live event |
| 11 | Unexpected live sequence. Venue fenced. |
| 12 | Conflicting last-live replay. Venue fenced. |
| 13 | Published epoch space exhausted |

A BBO query samples the pre-edge quote state and all venue epochs alongside the native result. This includes a query accepted on a seal or gap edge. Current health is provided independently. The per-row age latch prevents a quote older than half the tick modulus from becoming fresh after a complete wrap. The modular tick can stay constant or advance by strictly less than half the range per edge. Age latching assumes the native tick is continuously sampled without a discontinuity. Reset removes all quotes, images, sequence state and held requests.

## Pin-level evidence

![A conflicting retry fences venue zero, venue three remains live, and a new image publishes](docs/venue-epoch.svg)

At 235 ns an altered repeat of the previous venue-zero quote returns conflict and moves the health mask from `0b1001` to `0b1000`. Venue three confirms a heartbeat while venue zero uploads its private image. At 315 ns seal publishes venue zero's epoch two and restores its health bit. The query on the seal edge still returns the pre-edge mask and prices. The first subsequent query uses the new book, even as a later gap fences the live venue again.

```sh
make test-venue-epoch
make VENUE_EPOCH_SEED=48371 VENUE_EPOCH_CYCLES=2100 test-venue-epoch
make lint-venue-epoch synth-venue-epoch formal-venue-epoch venue-epoch-waveform
```

The independent dictionary model computes checksum with Python's standard IEEE CRC, tracks quote age against unbounded elapsed ticks, and compares full native BBO, held acknowledgement and source provenance every cycle. Directed cases cover peer progress, wrong CRC, both gap paths, exact retry across sequence wrap, old epoch, warm reset, abort and epoch exhaustion. Bounded proofs check publication ownership, sequence advancement, stable held responses, and reachability of publish, duplicate and conflicting retry. The default top synthesizes to 18,514 generic cells before technology mapping. Device-specific timing is unmeasured. [Reference](quote_venue_epoch_vectors.py) · [Pin bench](tb_quote_venue_epoch_selector.sv) · [Formal tasks](venue_epoch.sby)
