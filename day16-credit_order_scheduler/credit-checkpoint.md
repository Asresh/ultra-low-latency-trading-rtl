# Native vector-credit checkpoint and ownership audit

An egress operator can use the checkpoint to diagnose a descriptor leak on
an order-entry adapter. For example, the port can retain byte pressure
after the packet reader returned its descriptors. The image identifies
each live lease and its cumulative progress so the recorder can compare
those results with the adapter's retained trace. Capturing both scopes in
one hardware transaction avoids reading per-lane counters from different
cycles while normal returns continue.

```mermaid
flowchart LR
    Book["Booking request"] --> Gate["Native vector credit ledger"]
    Progress["Cumulative resource return"] --> Gate
    Gate --> Grant["Grant and return receipts"]
    Host["Checkpoint request"] --> Drain["Bounded native drain"]
    Grant --> Drain
    Drain -->|"Pause new native input"| Gate
    Gate -->|"Indexed lease and native counters"| Copy["Copy ownership rows"]
    Drain --> Copy
    Copy --> Verify["Recompute lane and port debt"]
    Copy --> Frozen["Immutable image and CRC-32"]
    Verify --> Audit["Audit receipt"]
    Frozen --> Recorder["Host recorder"]
    Audit --> Recorder
    classDef traffic fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef control fill:#ede9fe,stroke:#7c3aed,color:#2e1065
    classDef audit fill:#dcfce7,stroke:#16a34a,color:#052e16
    class Book,Progress,Gate,Grant traffic
    class Host,Drain,Copy control
    class Verify,Frozen,Audit,Recorder audit
```

## Capture and release

Use [vector_credit_checkpoint_gate.sv](vector_credit_checkpoint_gate.sv)
as the native vector gate with checkpoint ports. Its booking and return
interfaces use the [existing lease protocol](vector-credits.md).
Offer `cp_valid` and a nonzero, strictly increasing `cp_id`. One
transaction can be outstanding. A valid request pauses new booking and
return handshakes on its acceptance edge, then waits for already held
native grants and acknowledgments to transfer. The rest of the design
continues to honor ready/valid on those held outputs.

Once the native receipts drain, the checkpoint samples the live port and
lane counters and copies one actual lease-table row per clock. A successful
grant that was waiting during the drain has acquired a publisher by then.
An active row can retain zero debt in either resource. The other resource
still owns the lease. A retired row keeps its last generation, including an
exhausted generation. Its remaining fields are filled with zero.

The freeze lasts one drain phase plus `SLOTS` copy clocks. When the last row
is copied, the native ledger resumes immediately. A slow image reader or
terminal recipient can hold a frozen record without holding the booking and
return channels. If a held native receipt exceeds `DRAIN_MAX` drain clocks,
the transaction produces `DRAIN_TIMEOUT` with no image. Normal handshakes
resume and the held receipt keeps its payload and transfer contract. Submit
a higher identifier after the adapter or receipt sink makes progress.

The capture covers the vector ledger's local resource ownership. Combine it
with the corresponding durable adapter and venue evidence when investigating
physical transmission or exchange acceptance. Preserve the adapter's
ownership records and use a fresh run identity when coordinating reset.

## Image and verification contract

Each `image_valid/image_ready` beat carries `image_id`, `image_slot`,
`image_row` and `image_last`. The slot order runs from zero to
`SLOTS - 1`, including inactive slots. From most to least significant,
the row packs `{active, published, lane, run, generation, allocated_d,
allocated_b, released_d, released_b}`. The two flags are one bit each.
Lane width is `ceil(log2(LANES+1))`. The configured descriptor and byte
widths are used for each original allocation and its cumulative return.

The verifier checks publication, indices, complete identity, positive
allocations and valid cumulative progress. It excludes malformed rows
from the reconstructed sums and labels their positions in `done_bad_rows`.
For every valid active row, it subtracts progress from the allocation and
adds the outstanding vector into its lane and the port using widened sums.
The final report includes the live bitmap, bad row and lane bitmaps,
port mismatch bits for descriptors and bytes, recorded native port amounts,
and reconstructed port amounts. Bit 0 represents slot or lane zero.

`done_crc32` is the IEEE reflected CRC-32 over all rows in slot order. Encode
each row as exactly `ceil(row_width/8)` little-endian bytes with unused high
bits padded to zero. Python's `zlib.crc32` can check the same byte sequence.
The CRC covers rows, while the terminal receipt carries the capture identity
and aggregate checks. Accept the complete image through its terminal receipt.

| Status | Meaning |
| --- | --- |
| 0 `VERIFIED` | Every row has valid shape, and both reconstructed vectors agree with every recorded scope. |
| 1 `BAD_ID` | The checkpoint identifier was zero, repeated, or decreasing. |
| 2 `DRAIN_TIMEOUT` | A native output remained held through the drain bound. |
| 3 `BAD_ROW` | The captured image contains malformed ownership rows. The bad-row bitmap identifies them. |
| 4 `BAD_TOTAL` | At least one native lane or port counter disagrees with the captured rows. |

Both failure classes that follow capture stream the checked evidence before
the terminal verdict. A bad ID or drain timeout returns only the receipt
with zero image metrics. The optional standalone checker supports another
indexed ledger with an equivalent guarantee of stable rows and counters
throughout its pause.

## Checked native simulation

![The captured ledger image remains fixed while live credit returns and bookings resume.](credit-checkpoint-waveform.svg)

Checkpoint 1 transfers at 65 ns while a native grant is held. That grant
transfers at 95 ns. The copy finishes and live traffic resumes at 145 ns.
The first image row becomes valid at 155 ns and waits for its recorder until
245 ns. During that wait, a two-descriptor return posts at 175 ns, and a second
booking increases live byte debt from 10 to 18 at 205 ns. The frozen
image and verdict continue reporting the original 10 bytes.

![A checkpoint drain timeout leaves the held native return acknowledgment intact.](credit-checkpoint-timeout.svg)

Checkpoint 3 transfers at 695 ns while a cumulative return acknowledgment
waits. Its bounded drain expires at 735 ns. The native acknowledgment still
transfers at 785 ns. Checkpoint 4 captures the following quiescent state and
publishes its first image row at 865 ns.

```sh
make test-checkpoint lint-checkpoint synth-checkpoint formal-checkpoint waveform-checkpoint
```

The independent Python checker calculates ordered rows, wide sums, fault
masks and CRCs across three standalone RTL geometries. It injects malformed
live and inactive rows, lane-only mismatches and sums beyond the native field
width. The linked fixture books and releases real leases, reuses a slot on
its final-return edge, compares four complete images against the independent
ledger, and verifies identifier rejection and timeout. The 13-step reduced
formal runs check the comparison protocol and the native binding under
unconstrained ready/valid traffic.
