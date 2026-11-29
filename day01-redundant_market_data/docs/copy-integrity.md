# Exact redundant-feed copy evidence

A market-data gateway can use the integrity receiver to investigate two live paths that disagree after the first copy has already reached a trading strategy. The receiver keeps its first-admitted release policy. A separate evidence stream identifies the original session epoch, sequence, packet origin and first unequal message byte. An operations process can track per-session skew, compare live A with live B, and use a sticky interfeed disagreement when deciding whether to suspend a symbol group or start a book recovery.

```mermaid
flowchart LR
    A["Live feed A"] --> F["Frame capture and validation"]
    B["Live feed B"] --> M["Shared physical input"]
    R["Admitted recovery replies"] --> M
    M --> F
    F --> T["Per-session reorder admissions"]
    T --> N["First admitted message continues to ITCH"]
    T --> H["Exact resident and retired history"]
    H --> C["Canonical and live A/B comparisons"]
    C --> Q["Bounded evidence queues"]
    Q --> D["Health, mismatch detail and skew"]
    classDef net fill:#dbeafe,stroke:#1d4ed8,color:#172554
    classDef receiver fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef state fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    classDef output fill:#ffedd5,stroke:#c2410c,color:#431407
    class A,B,R,M,F net
    class T,N receiver
    class H,C,Q state
    class D output
```

## Capture and retention

The top uses a single receiver clock and the existing multi-session configure, event and recovery-request ports. Connect `feed_repair[1:0]` to the frame origin at each physical lane. Its value transfers on the first accepted beat and follows that datagram through both capture banks. Live traffic on physical lane 0 becomes origin 0. Live traffic on physical lane 1 becomes origin 1. A trusted admitted repair becomes origin 2 on either lane. The tagged repair mux assigns the repair marker from its packet owner, including during a held beat. In an integration with the recovery guard, drive its approved datagrams to the tagged mux's second input. [Audited receiver](../integrity_market_data.sv) · [Tagged repair mux](../mold_repair_lane_mux_with_source.sv) · [Recovery admission](recovery-guard.md)

Each session remembers the exact body and accepted clock of the first admitted copy. If repair supplied it, the observer also learns the first usable live copy. A later live copy can then be compared both against the canonical repair and against the independently retained opposite live feed. Only a true opposite live-origin disagreement raises `integrity_suspect`. Same-origin repeats and repair differences remain visible as evidence and counters. The observer receives candidates only after full datagram validation. Oversized bodies, bad or misaddressed datagrams, session notices, and ahead-of-window drops follow the existing receiver path.

A comparison is resident when the receiver still holds that sequence in its reorder window. A copy is late when it reaches the candidate arbiter after the message already transferred to the ITCH serializer. The latter can precede transfer of the final decoded event. A same-clock release and duplicate use the pre-edge reorder disposition. A retired copy is eligible while its unsigned modular distance behind the receiver's next sequence is between one and `RETIRED_HISTORY`, including across sequence wrap. The history uses enough low-bit addresses for the entire resident window plus that retired interval, with an exact sequence and epoch check on every lookup. A later copy outside retention gets a receipt with no comparison anchor.

`MESSAGE_BYTES`, `WINDOW` and `SLOTS` retain the underlying receiver's geometry constraints. The optional top defaults to 16 retained sequences after release, four evidence entries per slot and a 48-bit modular clock. Set `RETIRED_HISTORY=0` to disable observation. Positive values add storage proportional to retained history plus reorder window. `TICK_W` sets the comparison's clock-difference modulus. The tested synthesis result is generic. Memory mapping and clock limits depend on the target FPGA.

## Evidence and health ports

Each slot publishes into its own evidence queue. A held round-robin arbiter couples the selected entry to `integrity_valid`, `integrity_ready`, `integrity_slot`, and `integrity_data`. The complete entry stays stable until transfer. When a local queue stays full, the observer drops the new evidence word and counts the loss. Every comparison still updates its health and counters, and the market-data path continues at its original flow control. An epoch install clears that slot's history and epoch-local health. Already queued evidence retains the old epoch. The shared reset clears queues and lifetime counters.

| Evidence field in order from most significant | Width and meaning |
| --- | --- |
| Epoch and sequence | `EPOCH_W`, 64 |
| Arrival, canonical and live-anchor origins | 2 bits each. Value 3 means unavailable |
| Flags | Late, history known, repeated origin, canonical differs, live peer valid, live peer differs |
| Body lengths | 16 bits each for canonical, arrival and live anchor |
| Clock differences | `TICK_W` each since canonical and since live anchor |
| First differing byte positions | `clog2(MESSAGE_BYTES+1)` each for canonical and live comparisons |
| Differing byte values | 8 bits each for canonical-before, canonical-after, peer-before and peer-after |

Offsets start at byte zero. For a length difference with an equal shared prefix, the offset is the first missing byte. The missing value is encoded as zero. The length fields distinguish an absent byte from an actual byte with value zero. An unavailable comparison or exact match has zero offsets and difference bytes. Skew describes when complete validated message candidates reached the receiver arbiter. It includes transport, validation and local queue delay.

Select a slot with the existing `monitor_slot` and use `integrity_stats_index` to read `integrity_stats_data`. Event counters saturate at 32 bits. The first-occurrence skew maxima also clamp at 32 bits. Repeated origins can still produce comparison results, while their elapsed replays leave the first-occurrence maxima intact.

| Index | Counter or gauge |
| ---: | --- |
| 0 | Canonical records stored |
| 1 | Known resident comparisons |
| 2 | Known late comparisons |
| 3 | Copies without a retained comparison anchor |
| 4 / 5 | Canonical equal / differing comparisons |
| 6 / 7 | Opposite live origins equal / differing |
| 8 | Repair-origin records considered for storage or comparison |
| 9 | Repeated-source comparisons |
| 10 / 11 | New evidence dropped in current epoch / since shared reset |
| 12 / 13 | Maximum first-occurrence live pair / canonical skew |
| 14 | Total comparison attempts |
| 15 | Current evidence entries in the slot queue |

## Verify with real packet framing

```sh
make test-copy-integrity lint-copy-integrity synth-copy-integrity formal-copy-integrity waveform-copy-integrity
```

The stand-alone model compares exact Python byte strings with independent dictionary history and deque-based output ownership. Its campaigns cover poisoned padding, length-boundary differences, both time and sequence wrap, an exhausted evidence queue, and depth-one simultaneous service. The native fixture sends real MoldUDP payloads through both capture lanes and the tagged repair mux. It checks each admitted packet body's exact origin, every normalized market-data word and the evidence arbitration every cycle. The reduced formal model checks first-byte minimality, exact epoch and sequence affiliation, provenance, queue bounds, held evidence and loss accounting. [Independent model](../copy_integrity_model.py) · [Native fixture and driver](../copy_integrity_verify.py) · [Bounded formal](../formal/copy_integrity.sby)

![Repair supplies the canonical message and later live feed copies disagree](copy-integrity.svg)

At 635 ns the receiver reports a disagreement for its still-resident sequence ending in `ffff`. The repair marker appears on physical B from 850 to 910 ns. The repair-supplied canonical sequence ending in `fffe` reaches the market-data stream at 1,055 ns, and the first live A copy arrives later. At 1,775 ns the live B comparison reports a late exact A/B disagreement for `fffe`. The receiver transfers the canonical sequence once.

![An old report remains stable across the native epoch install](copy-integrity-epoch.svg)

The evidence sink goes low at 5,050 ns and holds epoch-one evidence from 5,225 ns. A peer-slot normalized update still appears at 7,925 ns. The receiver installs the new slot-zero epoch at 8,805 ns with the older evidence held. After the sink reopens at 8,990 ns, old receipt words drain. The comparison for the reused numeric sequence appears with epoch two at 9,625 ns.
