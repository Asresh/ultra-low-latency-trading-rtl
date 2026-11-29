# Revision-qualified venue close statements

A clearing or operations team can reconcile end-of-session cash and positions
from an independently received venue statement against the gateway's paired
executions. For example, two accounts can use the same execution ID namespace
on separate connections. The native ledger keeps their signed exposures
separate. The close comparison reports both expected and venue values for a
mismatched account, so a supervisor can investigate that scope before archiving
the session. A late correction can invalidate the approval even after an exact
comparison has reached the receipt channel.

```mermaid
flowchart LR
    G["Order gateway evidence"] --> Part["Native partition reconciler"]
    C["Independent drop-copy evidence"] --> Part
    Part -->|"Paired fill, bust, epoch"| Ledger["Native settlement ledger"]
    Part -->|"Pending work and incidents"| Guard["Close qualifier"]
    Ledger -->|"Balances, deferred busts, revision"| Guard
    Ledger -->|"Captured revision and rows"| Compare["Statement comparator"]
    V["Venue close statement"] --> Compare
    Guard --> Compare
    Compare -->|"Canonical rows and receipt"| A["Operations audit"]
    Compare -->|"Same-edge authorization"| Archive["Session archive"]
    classDef l fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef c fill:#ede9fe,stroke:#7c3aed,color:#2e1065
    classDef a fill:#dcfce7,stroke:#15803d,color:#052e16
    class G,C,Part,Ledger l
    class Guard,Compare,V c
    class A,Archive a
```

## Native integration

[drop_copy_close_ledger.sv](drop_copy_close_ledger.sv) receives the
[partition reconciler](drop_copy_partitions.sv)'s existing typed diagnostic
stream and exposes the same settlement receipts as the standalone ledger.
The native ledger keeps processing during comparison. Its revision advances
on every accepted definitive match or epoch change, including an attempt that
the projection later rejects. Revision counters saturate. A new comparison
requires remaining revision capacity.

Connect `partition_epochs` and `partition_incidents` directly. Drive
`partition_busy` whenever any relevant upstream adapter has buffered work,
a primary/copy or epoch offer is present, a partition has pending observations,
or ordered evidence recovery is in progress. The signal must cover same-edge
ingress and any queued replay the close path should count. The ledger also
checks that both native stages are drained, their epochs agree, and no
retained `BUST_FIRST` execution is awaiting its fill. Evidence address,
format and epoch failures or a failed settlement posting latch
`projection_fault` until coordinated hardware reset. Preserve and reconcile
that incident through the normal evidence recovery process before starting a
new close session.

`capture_enable` is the trusted supervisor's permit that the declared
session scope is closed to new adapter work and evidence coverage is complete.
Upstream qualification includes venue statement authentication, the account
and session mapping, and agreement on quantities, price units and side signs.
Carry the permit and all readiness evidence on the comparator clock. A
complete archive needs the evidence and settlement state through the selected
revision. Persist that state before resetting the hardware session.

The standalone [drop_copy_close_statement.sv](drop_copy_close_statement.sv)
also accepts an externally managed revision and same-clock snapshot pins.
That integration supplies the same quiescence guarantee and must advance its
revision on every relevant mutation, including any checkpoint restore. Reset
the comparator and its caller together if identifiers or revisions have to
restart.

## Statement protocol

Each channel transfers on a rising edge with both valid and ready high.
Supply a nonzero, strictly increasing `request_id` and the current
`request_revision`. Every new ID is consumed even if the arm is rejected.
On a successful arm, the comparator copies all native rows and permits the
loader to offer one row per namespace in any order. Each row carries that
statement ID and the ledger's epoch, signed net position, signed cash debit,
and count of retained live fill fingerprints. Buy quantity and debit are
positive, and sale quantity and debit are negative. The live count counts
fills available for bust processing.

The matching seal command takes priority over a simultaneous row offer.
Seal after all rows have transferred, or set `seal_abort` to abandon the
collected statement. Wrong row IDs, out-of-range namespaces and repeated
rows mark the transaction malformed. First rows are retained, and a later
valid row cannot undo a format failure.

For a complete statement the result stream presents namespaces in order
from zero upward. Each detail contains a native and a submitted row packed
as `{epoch, position, cash, open}`. Position and cash deltas compute
statement minus native with one extra sign bit. The four-bit difference mask
maps most to least significant as epoch, position, cash, and live count.
The last namespace asserts `detail_last`. `done_seen` and
`done_discrepant` are per-namespace bitmaps, with namespace zero in bit zero.

| Receipt | Meaning |
| --- | --- |
| 0 `EXACT` | Every row matched and the native revision remained qualified through the final detail transfer. |
| 1 `BAD_ID` | The requested identifier was zero or already consumed. |
| 2 `STALE_REQUEST` | The request revision differed from the live revision. |
| 3 `NOT_QUIET` | The native ledger could not be safely sampled. |
| 4 `FORMAT` | A row or seal named an invalid namespace or transaction, or repeated a row. |
| 5 `INCOMPLETE` | The statement sealed before all namespaces supplied rows. |
| 6 `ABORTED` | The sender ended collection with its matching abort. |
| 7 `CHANGED` | The native revision changed or quiescence was withdrawn while collecting or emitting the rows. The streamed details still compare against the captured snapshot. |
| 8 `REV_EXHAUSTED` | The revision was at its maximum when the statement was requested. |
| 9 `DISCREPANCY` | One or more rows differed. The bitmap identifies those namespaces. |

**Qualify a close only on the receipt edge with `close_authorized` high.**
The receipt is a stable record of the captured comparison. A native change
after the report becomes valid suppresses the authorization pulse even if the
held status remains `EXACT`. The qualifier remembers any loss of quiescence
through the transaction, including a transient change with no new revision.
If a bust or late fill invalidates close, compare a fresh statement ID at the
updated revision.

## Measured RTL traces

![A complete venue statement identifies the second namespace and reports its signed position and cash deltas.](close-statement-waveform.svg)

The native fixture books a four-share buy in namespace 0 and a six-share sale
in namespace 1. The host supplies namespace 1 first. Its venue close row
reports position −4 and cash debit −100, while its native row contains −6
and −114. The canonical namespace 1 detail becomes valid at 285 ns with
deltas +2 and +14. The epoch and live fill count also disagree, producing
mask `0xf`. The terminal discrepancy appears at 325 ns.

![A native bust advances the ledger revision while an exact statement receipt is held.](close-revision-waveform.svg)

Statement 2 publishes an exact receipt at 495 ns for revision 3. A native
bust commits at 555 ns and advances revision to 4. When the original receipt
transfers at 605 ns it carries revision 3 and the original exact verdict,
with authorization low. Statement 3 captures the revised native ledger and
authorizes close at the 775 ns transfer.

```sh
make test-close lint-close synth-close formal-close waveform-close
```

The independent Python model generates 633 terminal comparisons across
one, three, and five namespaces and checks positive and negative widened
arithmetic, ordering, malformed rows, truncation, all terminal statuses,
and a revision change under a held exact receipt. The native fixture drives
the actual partition ports and verifies a late bust, an unresolved bust whose
net arithmetic remains zero, its eventual matching fill, and invalid routing
evidence. The reduced formal check explores 13 steps and reaches five
covers, including exact authorization and an exact receipt whose
authorization is withheld. Generic synthesis checks the native close ledger
at its default geometry.
