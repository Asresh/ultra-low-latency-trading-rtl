# Portfolio checkpoint reconciliation

A risk operator can use the checkpoint controller before resuming an order route after a supervised replay. It compares the live portfolio gateway's account and firm exposure against the state reconstructed from an independently verified audit journal. A difference in gross reserve, executed turnover, open count, controls, or epoch appears in an immutable per-scope report and a transaction verdict.

The controller stages and validates the checkpoint before pausing admission. A short fence then holds new requests, drains accepted work and its audit receipts, reads the existing account and firm ledger, and releases admission after the controller's final receipt transfers. The check is read-only. An operator who needs to keep trading disabled after a difference should hold the independent gateway halt or leave the upstream route closed. Both orders and incoming reconciliation events can wait behind the fence, so use it at a controlled operating boundary with a consumer ready to drain receipts.

```mermaid
flowchart LR
    J["Anchor and verify journal"] --> P["Stage all account rows and firm total"]
    P --> F["Fence new commands"]
    O["Previously accepted commands"] --> D["Drain gateway and ordinary audit"]
    F --> D
    D --> R["Read each native portfolio scope"]
    R --> M["Compare exposure, caps, epoch and totals"]
    M --> S["Scope reports and final verdict"]
    S --> A["Reopen command admission"]
    classDef host fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef gate fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef data fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    classDef result fill:#dcfce7,stroke:#15803d,color:#052e16
    class J,P host
    class F,D gate
    class O,R,M data
    class S,A result
```

## Connect it to the portfolio gateway

All channels share the portfolio reference clock. Connect the order and native policy commands through separate one-entry ingress gates. Their `empty` and the controller's internal ordinary control gate establish that all previously accepted commands reached the gateway. After a sealed checkpoint, the controller waits for the real portfolio gateway's `ctl_ready`. This port stays low until it has completed older work and transferred its ordinary order or control reply. Route the two ordinary reply sinks independently and leave them able to accept valid receipts during a fence. [Synthesizable gate and comparator](risk_checkpoint_gate.sv) · [Controller ports](risk_checkpoint_reconcile.sv) · [Native integration wiring](tb_risk_checkpoint_reconcile.sv)

Pack the native command as `{op, firm, account, cap_mask, gross_limit, count_limit, usage_limit, epoch}`. Connect the complete native control response to the checkpoint controller. Ordinary control response payload can connect directly to its regular sink because `ctl_m_valid` routes response ownership. Internal scan reads use the existing opcode 1 with the selected account and use account zero when the firm bit is asserted. The controller owns all native portfolio control requests during a scan. The original order and portfolio tops can run without this optional subsystem.

The ingress gates hold a previously accepted command stable even if admission drops while the gateway is busy. A live command accepted on the sealing edge belongs to the pre-fence history and must drain. A producer arriving after sealing holds its valid and payload until the final receipt transfers and ingress reopens. Round-trip duration depends on outstanding normal receipts, account count, and report stalls. The controller offers one scope report at a time, so each report must transfer before the next read. It holds backpressured reports and the completion stable.

## Checkpoint transaction

| Channel | Contract |
| --- | --- |
| BEGIN | Send a positive, increasing transaction ID and the expected 32-bit portfolio epoch. Reset begins a new ID interval. Each new accepted ID is consumed even if the upload fails. |
| ROW | Send one row for each account in ascending order, then the firm as index `ACCOUNTS` with `row_last=1`. Keep last deasserted for the account rows. A matching wrong index, last flag, count or cap format ends the upload. A different transaction ID counts as foreign and leaves the upload open. |
| ROW data | Pack unsigned `{gross, turnover, orders, cap_mask, gross_limit, count_limit, usage_limit}`. Amount fields use the portfolio gateway's `TOTAL_W`. Orders and count limit use `COUNT_W`. The three mask bits select gross, count and usage from bit zero. A disabled cap carries zero. |
| REPORT | Return transaction ID, scope index, native status, observed epoch, expected and actual view words, and field differences. Emit all account scopes and the firm, including ones with differences. |
| DONE | Return transaction ID, verdict, expected epoch, first observed epoch, OR of the field masks, number of scopes compared, and number of scopes showing a field difference or failed native read. On a rejected upload, zero scopes were compared and admission stays open. |

Report field bits zero through seven indicate gross reserve, turnover, open orders, cap mask, gross limit, count limit, usage limit, and epoch. The hardware separately checks the firm exposure against the sum of account scopes on both sides using wider accumulators. The active cap fields remain independent per scope. A successfully sealed transaction reports all scopes before the terminal verdict. The verdict priority after scanning is native read failure, epoch difference, observed totals, then field differences.

| Status | Verdict |
| ---: | --- |
| 0 | Exact match |
| 1 | Zero, repeated or decreasing transaction ID |
| 2 | Invalid row scope, completion flag, count or cap shape |
| 3 | Checkpoint firm total differs from its account sum |
| 4 | Native control read returned an error |
| 5 | At least one scope returned another epoch |
| 6 | A scope field differs |
| 7 | Observed firm total differs from its account sum |

Upload, readback, report and completion waits are backpressured. The producer finishes an upload with the last account and firm rows. A missing row can leave the controller waiting while regular admission stays open. After sealing, a blocked consumer holds the fence until it drains. A production host must provision the report sink and queue upstream fills across this pause. Reset clears the checkpoint transaction and normally also resets the connected portfolio gateway. Authentication and selection of the journal's terminal anchor belong to the host.

## Reproduce the audit and waveform

```sh
make test-checkpoint lint-checkpoint synth-checkpoint formal-checkpoint checkpoint-waveform
python3 risk_checkpoint.py verified-journal.jsonl --anchor YOUR_TRUSTED_TERMINAL_DIGEST --identity 1
```

The host compiler revalidates the whole sealed journal against the supplied terminal digest and runs the existing record-by-record replay model. It emits a JSON BEGIN and canonical scope rows, including the hardware profile. That replay derives gross from live order objects, while the RTL portfolio computes gross through incremental ledger changes. The simulation checker compares entire scope reports and native audit receipts, exercises narrow, wide and singleton geometries, and injects altered control statuses, epochs and amounts without changing the native gateway. The reduced single-account formal build checks stable reports and completions, isolation of scan responses, and the contract for a successful verdict for 18 edges. [Host compiler](risk_checkpoint.py) · [Independent oracle](checkpoint_vectors.py)

![Simulation shows the checkpoint waiting for earlier audit receipts, reading each scope, and holding new ingress until completion](checkpoint-waveform.svg)

At 295 ns the scope rows seal, and ingress closes with two prior audit receipts still outstanding. A new amendment begins waiting at 300 ns. The first pending fill receipt transfers at 375 ns and the second pending read receipt transfers at 545 ns. The internal portfolio READ transfers at 555 ns and observes gross 70 (`0x46`). The remaining account scopes and the firm produce their held reports, then completion asserts at 915 ns. The sink accepts completion at 1,005 ns. The amendment can transfer at the next rising edge.
