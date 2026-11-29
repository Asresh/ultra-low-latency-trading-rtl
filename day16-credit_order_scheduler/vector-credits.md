# Atomic descriptor and byte reservations

A transmit adapter can exhaust descriptors and packet memory independently.
The [vector credit gate](vector_credit_gate.sv) books both dimensions before
admitting an order. It enforces the local lane limits and the shared port
limits together. Each lease has a slot, generation and adapter run identity.
Completed byte and descriptor releases can arrive in either order.

For example, a large order may occupy two transmit descriptors and
900 buffer bytes. The adapter can release the bytes as soon as its DMA
reader finishes, while keeping both descriptors until the encoder recycles
them. Another session can use the now-free shared bytes if it also has
descriptor budget. Treat these as transport resource returns. Venue order
acceptance continues through the causality gate or the session's own
acknowledgment logic.

```mermaid
flowchart LR
    I["Selected candidate with both costs"] --> B["Per-lane and shared port budgets"]
    B --> G["Held grant and lease token"]
    G --> T["Transport adapter"]
    T -->|"Cumulative byte progress"| R["Validate run, slot and generation"]
    T -->|"Cumulative descriptor progress"| R
    R -->|"Apply only new credit"| B
    R --> A["Independent acknowledgment"]
    classDef workflow fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef budget fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef retirement fill:#dcfce7,stroke:#16a34a,color:#14532d
    class I,G,T workflow
    class B budget
    class R,A retirement
```

## Admission and identity

The upstream scheduler selects a candidate and presents an available
slot, lane, positive descriptor and byte costs, a nonzero run identity,
an application tag and the opaque payload. The slot namespace belongs to
the local adapter. The default port has 12 descriptors and 2,048 bytes.
Each default lane has six descriptors and 1,024 bytes. Override the port
parameters and the packed per-lane capacities to match the adapter.
Lane zero occupies the least significant concatenation field.

On input transfer, the ledger checks the entire budget vector. A valid
same-edge return takes effect before deciding the new booking. A release
can therefore make an eligible offer pass or free the same slot for a
new generation without an intervening empty edge. Each booked vector
uses a nonzero, nonwrapping generation. The slot remains occupied until
both acquired amounts are completely returned. The receipt echoes the
full request. Send the opaque payload on the successful grant handshake.

| Grant status | Meaning |
| ---: | --- |
| 0 | Both resources booked at both scopes. |
| 1 | Invalid slot, lane, run or cost fields. |
| 2 | Prior lease still owns the requested slot. |
| 3 | Successful reuse would exhaust the slot's nonreusable generation space. |
| 4 | The offer exceeds at least one resource budget. |

The generation is zero on failure. A limit reports the precise blockers
with bits zero through three corresponding to port descriptors, port
bytes, lane descriptors and lane bytes. All debit quantities and used
counters are unsigned.

## Cumulative completion protocol

The adapter issues a progress word after the corresponding successful
grant transfer. The ledger also recognizes returns on that grant edge
when the input identifies the same token. A return to a held and
unpublished grant reports stale. Run identity, slot and generation must
all match. Select descriptors with mask bit zero and bytes with mask bit
one. Fields for unselected dimensions carry zero.

A selected field is the **total released so far for that lease**. An
adapter can supersede an older message with a larger cumulative value.
Equal totals carry no additional release. A return that regresses one
selected dimension or overstates a resource rejects the entire return.
The acknowledgment gives the applied delta per dimension and the old
lease's terminal flag even when a new lease reuses that slot on the
same edge.

| Return status | Meaning |
| ---: | --- |
| 0 | At least one cumulative value advanced. |
| 1 | Invalid slot or mask/field encoding. |
| 2 | No published lease matches the complete token. |
| 3 | A selected value is below established progress. |
| 4 | A selected value exceeds the original allocation. |
| 5 | The selected values exactly repeat established progress. |

The booking and return channels have independent held receipts. A
backpressured return receipt delays subsequent returns, while new grant
decisions can still use the established balances. A backpressured grant
holds its payload and already booked credits, while accepted returns
for published leases can still free capacity. Reset clears both ledgers
and held receipts. Reconcile the adapter's resources and switch to a
fresh run identity across reset so evidence from the prior adapter run
cannot settle a new lease.

A credit gate can sit after an optional class or causal scheduler and
before the transmit adapter. Give the integration a place to retain
rate-limited candidates, or retire a denied attempt without sending its
payload. The vector ledger supplies admission and transport accounting.
The upstream scheduler owns class FIFO order and service arbitration.

## Verification

![A descriptor return leaves byte pressure in place until the byte buffer releases](vector-waveform.svg)

The first grant books three descriptors and ten bytes at 45 ns and stays
held. A predicted early return is rejected at 55 ns. A second lane books
another four descriptors and eleven bytes at 85 ns. At 105 ns a candidate
fails multiple budgets. A two-descriptor return at 125 ns reduces only
descriptor pressure. The next offer at 145 ns is blocked solely by port
bytes. At 175 ns a validated byte return frees enough room for the grant
at 185 ns. At 265 ns a single edge closes the original slot and books
its next generation.

`make test-vector` checks 15,600 exact cycles across three geometries
with 8,153 grant receipts and 8,488 return receipts. The independent
ledger sums outstanding resources from live leases and compares every
RTL pin. Cases include all status values, partial and duplicate progress,
cross-dimension rejection, held leases, finite generations, and 131
same-edge retire and reuse events. `make formal-vector` checks 11
edges in a reduced geometry and reaches three witnesses.
`make synth-vector` checks generic structure and `make waveform-vector`
regenerates the trace.
