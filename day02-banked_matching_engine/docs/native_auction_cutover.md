# Native auction-to-continuous cutover

The cutover controller connects the scheduled call auction to the continuous reserve matcher. A venue can use it to open continuous trading in one instrument after an opening or reopening cross. It checks the scheduled close as the published event stream transfers, preserves the residuals in original order, and stages them in an empty matching bank. An opening market order held at that bank can enter as soon as the verified result transfers. The matching book then fills the carried orders under its existing price and time priority rules.

The controller fences only the selected continuous bank. A neighboring bank can still accept orders and send ordinary replies. Auction results, including trades and another instrument's scheduled close, keep their original stream. The controller follows one selected close at a time. The auction may already have executed trades before the migration fails, so an operator can use the raw auction history and retained carries to recover the residual book.

```mermaid
flowchart LR
    S["Scheduled call auction"] --> A["Ordinary result stream"]
    A --> T["Check selected close identity, sequence and totals"]
    T --> H["Retain representable carry rows in original order"]
    P["Earlier continuous commands"] --> F["Fence selected bank and drain ordinary replies"]
    T --> F
    F --> R["Native empty-book snapshot"]
    H --> W["Native BEGIN then staged ROW writes"]
    R --> W
    W --> C["Native COMMIT or owned ABORT"]
    C --> D["Held cutover verdict"]
    D --> L["Resume selected bank or keep it quarantined"]
    O["Other continuous banks"] --> N["Native matcher and ordinary response arbitration"]
    classDef auction fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef stage fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    classDef guard fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef native fill:#dcfce7,stroke:#15803d,color:#052e16
    class S,A auction
    class T,H,D stage
    class P,F,R guard
    class W,C,L,O,N native
```

## Integration

Connect both engines and the controller to the same synchronous reset and reference clock. Use identical bank, quantity, owner, tag, and sequence widths on both sides. Auction and reserve price grids and slot counts may differ. The two grids must use the same tick units and origin. The controller rejects a carry that cannot be represented in the destination geometry.

1. Prepare the opening or reopening auction. Make sure the destination continuous bank can be empty at cutover. Complete any earlier order or cancel work through the controller.
2. Transfer START with the bank, expected auction epoch and schedule tag before the matching scheduled close starts publication. The selected bank stops accepting ordinary commands on the START edge. A previously accepted command remains in the native input path and its complete ordinary response can still transfer. The controller keeps admission closed until DONE transfers.
3. Schedule the close through the original auction control interface. Connect the controller's auction transfer pulse to the physical result handshake, and provide its original bank, command sequence, event sequence, schedule bit, wrapper status and packed worker result. Raw results retain the existing sink and its flow control.
4. Route native reserve commands and responses through the controller. Keep the ordinary response sink able to accept older receipts while the selected bank is fenced. Reserve response headers contain bank, tag, command sequence, event sequence and order ID followed by the packed native result. The controller consumes its internal command responses and forwards ordinary results unchanged. One elastic command stage holds a native offer stable, and alternates between eligible ordinary traffic and internal work when both are waiting.

The application owns the schedule and invokes it on the original auction control interface. When using a cohort, several banks may publish the same scheduled tag and epoch, so the observer also matches the bank and validates its local event sequence modulo the configured width. Only automatic scheduled closes are eligible. Use `start_wait_cycles=0` to wait indefinitely, or configure a positive capture budget running from the edge after START. Native import steps rely on ready/valid progress after capture. A held auction result counts against a finite capture budget. A late close after expiry can still publish its ordinary records, but it cannot change the destination through the expired cutover.

The composed integration serializes selected-bank work at the fence and reads the true native archive snapshot behind the old commands. A nonempty destination is preserved. It may take several output edges to enumerate the orders before the controller can reject the cutover. If an older administrative restore owns an empty bank's staging state, the native BEGIN rejects the controller's attempt. The controller leaves that restore intact.

The reserve matcher stages imported rows using zero hidden peak and the full remaining quantity displayed. It checks the incoming identifiers, prices, quantities and uncrossed prices. A reject after the controller owns a staged image causes an ABORT. A rejected staged import leaves the active book unchanged. An ambiguous BEGIN or COMMIT acknowledgment, or a failed ABORT, quarantines the bank because the controller cannot establish ownership or visibility. Quarantine survives later commands and clears on the shared reset. Resolve the staged or possibly committed book before resetting a production session. The held completion has a commit flag only when the owned native COMMIT acknowledgment passed full validation. [Controller](../auction_reserve_cutover.sv) · [Close collector](../auction_close_capture.sv) · [Native composition](../tb_auction_reserve_cutover.sv)

The ordinary command and result interfaces are shared streams. The source can select another bank when its own queueing permits. A held ordinary result at the native arbiter may delay unrelated responses, including the bridge's replies. The controller bounds selected-state resources and cannot guarantee completion while either external sink is stalled.

## Transcript and reports

The initial CLEARING establishes the command sequence, clearing price, total paired quantity and live-row bound. Every selected result then advances the event sequence. Trade quantities must sum to the clearing total. A residual ID appears at most once across carries and expirations. DONE must echo the clearing price and quantity and the observed trade, carry and expiry counts. Carry quantity, ID, and limit must fit the destination geometry. A successfully checked DONE authorizes the continuous-book preflight.

| Status | Meaning |
| ---: | --- |
| 0 | Native commit acknowledged and the next continuous order may proceed after report transfer |
| 1 | Bank code outside the configured geometry |
| 2 | Capture budget expired |
| 3 | Invalid scheduled close identity, sequence, field, phase or total |
| 4 | A carry was unrepresentable in the continuous book |
| 5 | Destination snapshot contained active orders, preserved in place |
| 6 | Native operation rejected, with owned staged rows aborted where applicable |
| 7 | Read-only native result was malformed, or an owned row had an invalid acknowledgment and the stage was successfully aborted |
| 8 | Native ownership or commit outcome uncertain, bank quarantined |
| 9 | Start rejected because that bank is already quarantined |

DONE echoes the requested bank, epoch and tag. It includes the observed close command and final event sequences, latest native reserve result sequence, clearing price, paired quantity, trade and expiry counts, number of retained carries, prior continuous order count when known, native rejection reason and verified commit bit. Sequence counters can wrap in either engine independently. A retained carry can be read by zero-based `audit_index` as `{side, order_id, limit, quantity, owner}` until a new start. An unrepresentable carry is reported by status and remains in the separate auction result stream. The local audit memory holds representable checked rows in their original relative order.

## Reproduce

```sh
make test-cutover lint-cutover synth-cutover formal-cutover waveform-cutover
```

The fixture instantiates the real banked scheduler and reserve matcher. The independent Python scenario uses the auction price and time oracle to derive each auction event and uses a separate reserve ledger to audit every native command and response, including the begin and staged rows and the final commit or abort. It also checks the operator-visible completion, every retained row and ordinary responses. Scenarios include a shared schedule with identical tags across banks, low-bit sequence wrap, malformed counters and duplicate carries, unrepresentable IDs, valid but crossed residuals, a nonempty destination, a prior manual staging owner, and a corrupted commit acknowledgment. Three bounded geometries exercise distinct payload widths and FIFO depths. The reduced formal model checks held commands and results, selected-bank fencing and command ownership, and proves no commit can be offered until the close, empty destination, staging owner and every carried row have been confirmed within the checked bound. [Independent fixture and scoreboard](../cutover_verify.py) · [Formal harness](../formal/cutover.sby)

![Native simulation of an opening auction, carry transfer and continuous maker priority](cutover_waveform.svg)

At 375 ns the selected bank fences. Its scheduled deadline becomes due at 465 ns. The accepted close publishes two carry rows by 745 ns, and DONE transfers at 815 ns. The controller waits until the old ordinary response transfers at 915 ns. Its SNAPSHOT, BEGIN, two ROW writes, and COMMIT move through the native reserve interface. COMMIT is acknowledged at 1,175 ns. The verdict stays held through 1,225 ns, then the waiting IOC can transfer and fills maker ID 2 before maker ID 0 at the same limit tick.
