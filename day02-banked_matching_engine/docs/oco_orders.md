# Native one-cancels-other reserve pairs

An execution venue can link two resting orders for the same participant so the first execution retires the other quote. For example, a market maker can post two offers in one instrument and set a native cancellation condition before a taker reaches the first offer. The matcher removes the companion on the same clock edge that commits the first fill, even if that fill consumes only one displayed slice. A subsequent taker can observe the resulting book without waiting for a separate cancel request. [Reserve worker](../reserve_order_book_core.sv)

```mermaid
flowchart LR
    L["Link two verified resting IDs"] --> M["Native price-time selection"]
    A["Incoming FOK or IOC"] --> M
    M --> P["FOK capacity counts the first eligible member of each pair"]
    P --> F["Commit selected maker fill"]
    F --> C["Remove companion and compact ranks on the fill edge"]
    C --> R["Queue the companion's cancellation receipt"]
    R --> T["Continue the taker if shares remain"]
    S["Native snapshot and staged rows"] --> L
    classDef order fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef match fill:#dcfce7,stroke:#16a34a,color:#052e16
    classDef evidence fill:#fce7f3,stroke:#be185d,color:#500724
    class L,A,S order
    class M,P,F,C match
    class R,T evidence
```

## Enable and manage a pair

Set `ENABLE_OCO=1` on `reserve_matching_engine` or `reserve_order_book`. The feature uses the existing command and result widths. Pairs are local to an instrument bank. Each order can participate in one pair, the two IDs must differ, and the supplied owner must match both native records. A bank needs an additional free ID to admit a taker while both linked orders are live. [Banked top](../reserve_matching_engine.sv) · [Native command widths](reserve_matcher.md)

Use opcode 7, TIF 3, the primary ID in `order_id`, and the pair owner in `owner`. The existing STP field selects the management action. LINK and STAGE encode the companion ID in the low bits of `{price, quantity, display_peak, restore_visible}` with zero padding. For a geometry whose order ID fits in the quantity width, put the companion ID in `restore_visible`. The host encoder handles cases where it spans multiple fields. REMOVE and QUERY use a zero companion argument.

| STP field | Action | Side bit |
| ---: | --- | --- |
| 0 | Link two existing live owned orders | 0 |
| 1 | Unlink and leave both orders live | 0 |
| 1 | Cancel both members atomically | 1 |
| 2 | Inspect owned live order and its optional companion | 0 |
| 3 | Bind two already loaded rows inside a private native import | 0 |

Same-ID or out-of-range requests reject with ID. Missing members reject with ABSENT, wrong owners with OWNER, and conflicting membership or noncanonical fields with POLICY. STAGE requires an open import. The other pair commands apply to the live book outside an import. Amend and reduce keep the association attached to the same live ID. Ordinary cancel, owner-scoped mass cancel, and self-trade cancel-maker detach the retired member and leave any surviving peer as a regular order. Self-trade cancel-taker leaves the underlying pair intact. Subsequent reuse of either numeric ID starts unpaired.

## Match behavior and audit

For each eligible pair in an FOK preflight, scan maker priority by price and then age. The first crossing member contributes its total remaining quantity, including hidden reserve. If both cross, its companion would be canceled before executing and therefore contributes zero. If only one crosses, the member on the other side or outside the price limit still retires when its companion trades. Existing owner-based STP eligibility applies before the capacity check. The matcher can refresh surviving reserve slices after cancellation and continue using its normal price-time rules. [Execution path](../reserve_order_book_core.sv)

The actual maker fill and companion retirement update the book together. The fill is followed by one OCO cancellation record under the same bank, tag and command sequence. This record has its own normal event sequence and reports the exact retired total, visible quantity, peak, owner and tick. Its terminal bit closes the taker command if no shares remain. Otherwise the taker continues from the post-cancellation book. The bank retains its report through backpressure, while other banks can keep processing through their independent workers and queues.

OCO result kind 15 uses the four-bit reason field as the action code. For management results, `maker` is the primary ID, `level_count` is the companion ID when present, and `refresh` indicates current pairing. UNLINK and manual pair cancel echo the removed association with `refresh=0`. QUERY on an unpaired order has zero companion field. Native REJECT keeps its ordinary error layout.

| Action code | Meaning |
| ---: | --- |
| 0 | Linked live rows |
| 1 | Unlinked live rows |
| 2 | Inspected live membership |
| 3 | Canceled by fill. `maker` is the retired companion, `level_count` is the maker that traded, and `remaining` is the taker balance. |
| 4 | Linked two private import rows |
| 5 | Explicit pair cancel. Quantity and row fields describe the primary, while `level_total` and `level_visible` describe the companion. |

## Capture and restore

An OCO-enabled snapshot retains the existing row order and rank. Each paired row sets `refresh` and carries its companion ID in `level_total`. Both rows identify each other. The `OCO1` archive contains the checked native `RSV1` order image and a canonical sorted list of reciprocal same-owner pairs, protected by a checksum over the complete envelope. The legacy RSV1 capture reader rejects a paired stream so it cannot omit the association silently. [Archive compiler](../oco_checkpoint.py)

A restore tape sends native BEGIN and the ranked order rows, then one STAGE command per pair, and finally COMMIT. The archive compiler marks BEGIN by setting its STP field to 1. In that form the same low bits of the price/quantity argument used for a companion ID encode the expected pair count. It must fit within half the declared row count. COMMIT checks both counts. A missing or extra STAGE rejects without publishing a partial image. The live book remains separate during staging. A native abort leaves the active pair map and order rows intact. A successful native COMMIT publishes both together. For paired books, use the OCO-aware capture and native restore tape. The existing cohort controller uses its original reserve image schema.

```sh
make test-oco lint-oco synth-oco formal-oco waveform-oco
make OCO_SEED=42513 OCO_COUNT=520 test-oco
python3 oco_checkpoint.py inspect build/oco/wave/paired.oco
python3 oco_checkpoint.py restore build/oco/wave/paired.oco build/oco/restore-example.txt --bank 2 --first-tag 100
```

## Verification and measured waveforms

The independent reference keeps resting orders in a dictionary and sorts by price and arrival. It allocates FOK depth by visiting each pair once, and compares every native response and ready/valid boundary. Four geometries include a depth-one FIFO and a geometry whose order ID spans multiple quantity fields. The RTL bench also checks actual retirement before the deferred OCO report. It verifies full and partial fill triggers, reserve refresh, ownership, separately scoped cancellation, reprice priority, staged abort, incomplete and excess pair declarations, a captured archive restored and triggered in another bank, and sequence rollover. The 19-edge bounded proof checks reciprocal ownership, dense ranks, atomic retirements, staged publication, held output and absence of FOK expiry. Generic synthesis verifies structure, with device clock frequency dependent on implementation. [Order-level checker](../reserve_oco_verify.py) · [Formal tasks](../formal/oco.sby)

![The book removes the companion before the taker continues with the refreshed maker](oco_execution.svg)

At 395 ns, the first FOK fill commits against maker 0 and the physical live mask drops from `0b11` to `0b01` as maker 1 leaves. The deferred audit record remains pending until the bank can enqueue it. A separate earlier FOK with excessive size returns reason 11. The successful FOK appears as a fill at 425 ns, the companion's five-share cancellation at 435 ns, and subsequent fills against maker 0. The later one-share IOC removes both linked resting IDs on its fill edge at 555 ns.

![A staged replay publishes both pair members before the next native trigger](oco_restore.svg)

The replay targets bank 2. At 155 ns the live and pair masks both become `0b11` on the same native commit edge. The ordered responses later show the staged LINK at 185 ns and COMMIT at 195 ns. At 225 ns the real match removes the companion, and the paired cancellation appears at 245 ns.
