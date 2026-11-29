# Transactional settlement checkpoint and restore

The [checkpoint top](drop_copy_settlement_checkpoint.sv) adds a
hardware export and staged restore to the native matched-execution
ledger. It preserves per-namespace evidence epochs, open fills,
closed tombstones and bust-first identities. A restore reconstructs
signed balances from the exact surviving live rows before one bank
switch exposes the replacement.

For example, an operator can checkpoint a settled execution ledger
before a planned maintenance window. At restart, the operator can
verify the saved image, align the upstream evidence session to the
restored epochs, and reload exact open and closed executions.
Replayed fills remain identifiable after restoring the original
fingerprints. The capture and authorization of the replacement
image belong to the surrounding deployment.

```mermaid
flowchart LR
    N["Native paired diagnostics"] --> L["Active settlement bank"]
    L --> Q["Fence inputs and drain old receipt"]
    Q --> E["Exact epoch and lifecycle export"]
    E --> H["Host DCS1 image and CRC"]
    H --> V["Validate and load inactive bank"]
    V --> B["Rebuild live positions and cash"]
    B --> F["Verify revision and drain old receipt"]
    F --> P["Publish one bank on a rising edge"]
    P --> L
    classDef native fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef image fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef commit fill:#dcfce7,stroke:#15803d,color:#14532d
    class N,L,Q native
    class E,H,V,B image
    class F,P commit
```

## Transactions and consistency

The optional top exposes the original settlement stream and balances
alongside independent admin, image and terminal receipt channels.
Each admin header supplies an increasing nonzero tag, the expected
live revision, operation and CRC for a restore. A syntactically valid
tag is consumed even if its revision or image later fails. Reset
clears both banks and the tag and revision namespaces.

A relevant native diagnostic transfer increments the revision up to
its maximum. An export fences new inputs on the admin transfer
and waits for any already produced native receipt to drain. Its
output words remain stable through backpressure. The fence stays
closed while the snapshot words transfer. The terminal receipt then
carries actual export length, revision, and CRC.

A restore clears the inactive bank and uploads into it. Ordinary
native diagnostics continue through the active bank while the upload
runs. An intervening relevant diagnostic advances the revision.
The old bank stays selected if the final revision differs from the
expected revision. On a valid complete image, the controller stops
new diagnostics, drains any held native receipt and publishes the
reconstructed bank on a single edge. That edge increments the live
revision. A successful bank switch preserves exact snapshot contents,
including their evidence epochs. Coordinate the live adapters before
restoring an older epoch image.

The host can abort an incomplete upload. Once the final validated
word enters the commit fence, observe the terminal receipt. The
held terminal receipt stays immutable even if native processing
continues. An exhausted revision allows observation and export but
fences further restore transactions.

| Status | Meaning |
| ---: | --- |
| 0 | Export completed or staged image became active. |
| 1 | Admin tag is zero or fails to advance. |
| 2 | The expected revision is stale. |
| 3 | Malformed word shape or repeated execution within its namespace. |
| 4 | The received image disagrees with its declared CRC. |
| 5 | Caller aborted the upload. |
| 6 | Revision space is exhausted for restores. |

## Packed image and host interchange

The stream begins with one word per namespace containing its
16-bit epoch and canonical zero padding. Then it contains one
word per physical lifecycle slot. Each slot has a two-bit
state, 56-bit execution identity, and 89-bit stored fingerprint
from high to low. A free word is all zeros. Occupied words have a
nonzero execution identifier and quantity. Select the original
physical slot's namespace by its index modulo the namespace count.
No two occupied words in a namespace may share the same identity.
A restore must supply the exact layout in order and flag the final
word alone. LOAD includes the active transaction tag and an explicit
epoch-word flag.

Each 147-bit word is encoded as 19 little-endian bytes with zero
high padding. The checksum is reflected IEEE CRC-32 over all the
packed words in transfer order. The
[DCS1 host codec](settlement_checkpoint_image.py) supplies magic,
version, geometry, captured revision, word count and CRC in a
little-endian file header. Read the image with `make test-settlement-checkpoint`
and `python3 -B settlement_checkpoint_image.py read build/native-checkpoint.dcs`.
The host file is a bounded checkpoint format for the default
32-bit revision and up to 65,535 image words. Use an independently
trusted checkpoint source. Its CRC is a corruption check.

## Verification

![A native bust advances the active revision and prevents stale restore before a later atomic bank switch](settlement-checkpoint-waveform.svg)

The fixture exports all six epoch and slot words from the actual
native ledger. A concurrent bust at 675 ns advances the revision
to five and removes the live position. The older image reports
STALE at 735 ns. A subsequent authorized restore waits for a held
native receipt, then publishes both namespace totals at 905 ns.

The independent codec checks the exact exported words and CRC and
reads them back as a DCS1 image. The fixture covers duplicate
identity, checksum corruption, abort, held output, repeated tag,
and revision exhaustion. Four host tests also check geometry,
padding, torn input and canonical identity protection.
`make formal-settlement-checkpoint` checks 12 edges and reaches
three witnesses for publication, checksum failure and stale
revision. `make waveform-settlement-checkpoint` regenerates the
checked VCD figure.
