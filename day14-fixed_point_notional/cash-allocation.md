# Exact signed cash allocation

The [cash split allocator](cash_split_allocator.sv) takes one
signed settlement amount and an ordered list of beneficiary weights.
It returns integer allocations whose signed sum equals the original
settlement amount. It preserves exact fractional remainders for audit
instead of rounding each share independently.

A broker's allocation adapter can connect the output of the
[FX cash converter](fx-cash.md) to this block after a fill resolves
to the common reporting currency. For example, a credit of 16 units
with account weights 2, 2, and 3 splits to −5, −4, and −7 units.
The emitted sum is −16. Correlate the allocation tag with the original
fill and the FX receipt's selected rates and epoch in the surrounding
audit log. [Native linked fixture](tb_fx_cash_split_link.sv)

```mermaid
flowchart LR
    O["Normalized signed cash"] --> H["Transaction header"]
    W["Beneficiary IDs and weights"] --> L["Validate and stage rows"]
    H --> L
    L --> Q["Exact integer floor and remainder"]
    Q --> R["Award leftover units by remainder and input order"]
    R --> M["Ordered beneficiary allocations"]
    M --> A["Conserved terminal audit"]
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef math fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef sink fill:#dcfce7,stroke:#16a34a,color:#14532d
    class O,W,H source
    class L,Q,R math
    class M,A sink
```

## Integer arithmetic

For each weight w and positive sum of weights W, the divider obtains
the quotient and remainder of `abs(amount) * w / W`. Products use the
full combined amount and weight width. The
[variable divisor unit](cash_variable_divider.sv) shifts one quotient
digit per clock and uses the full weight sum as its denominator.
The amount path represents the most negative signed value without
an extra signed negation overflow because the magnitude is unsigned.

After all floors, the remaining magnitude is smaller than the number
of rows. One unit goes to each of the largest remainders until that
difference is closed. Equal remainders favor the earlier submitted
row. Every beneficiary gets either its floor or its ceiling. The sign
is applied after residual allocation. The implementation divides rows
sequentially and then emits results in the original order. The default
divider uses 81 quotient clocks per row, with separate launch and
result edges. A production clock target depends on device-specific
placement and the selected amount, weight and row widths.

## Transaction and audit

The BEGIN transfer supplies an arbitrary correlation tag, the signed
amount, and a positive row count within the configured geometry. The
default geometry accepts up to eight rows, 16-bit beneficiary IDs and
weights, and signed 65-bit amounts. Row indices start at zero. Each
staged row repeats the tag and supplies one unique nonzero beneficiary,
a positive weight, and a last bit agreeing with the declared count.
A foreign tag or malformed row is consumed and terminates the upload.
An optional abort handshake has priority over new rows while loading.
An incomplete upload waits for its rows or the caller's abort.
Failed uploads produce a terminal receipt with zero emitted rows.

Each valid output identifies the tag, index, beneficiary and input
weight. It carries the signed allocation, exact unsigned remainder
with respect to the summed weights, residual-award bit and last flag.
The output holds until transferred. The independent terminal receipt
appears after the last allocation transfers and reports the status,
emitted row count, number of awarded residual units and actual signed
sum. The next transaction starts after the terminal receipt transfers.
If a downstream accounting consumer needs whole-transaction commit,
stage the outputs with their tag and commit on the successful receipt.
Reset abandons any partly transferred transaction.

| Status | Meaning |
| ---: | --- |
| 0 | All beneficiary rows transferred. |
| 1 | Invalid declared count. |
| 2 | Row's tag differs from the open allocation. |
| 3 | Zero or duplicate beneficiary ID. |
| 4 | Zero row weight. |
| 5 | Row's last marker and declared count disagree. |
| 6 | Caller aborted the upload. |

## Checked waveform and tests

![Three signed allocations hold through backpressure and then produce an exact-total receipt](cash-split-waveform.svg)

The first test allocates −17 units across weights 2, 2, and 3.
The first two exact remainders tie at six and each receives a
residual unit. The three held rows carry −5, −5, and −7. The final
row transfers at 2,725 ns, and the terminal audit becomes ready
for its independent consumer.

`make split-test` compares 267 complete transactions and 736
allocation rows against the Python integer oracle in three
geometries. The test covers zero, signed extrema, large weights,
ordered ties, malformed uploads, abort, and both output stalls.
The native FX-linked fixture passes a successful conversion into actual
RTL allocation and blocks a missing conversion with no split emitted.
`make split-formal` checks 28 edges and reaches three witnesses.
`make split-synth` checks generic structure. `make split-waveform`
reproduces the selected trace.
