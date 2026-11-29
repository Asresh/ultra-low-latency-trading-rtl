# Checked sparse patch programs

[patch_program_gearbox.sv](../patch_program_gearbox.sv) applies
several sparse byte edits to one frame. Every selected range and
source-byte predicate must pass before the native splice bank
can release an edited frame. The program shares the
[splice engine](splice.md)'s two banks, unaligned lane handling,
trim/prefix logic and streaming CRC output.

## Where it fits

A market-data capture adapter can re-encapsulate a packet for a
replay environment. It may strip a capture transport prefix,
rewrite a message version field and two disjoint routing fields,
and append a new checksum. Before rewriting, require that the
original protocol and route bytes still match the captured
template. A frame from another template then produces a
precondition verdict and never appears on the edited output.
Protocol lengths, header checksums and other dependent fields
must also be included in the caller's edit program when applicable.

```mermaid
flowchart LR
    P["One patch program<br/>ranges, predicates, replacements"]
    I["Original input packet"]
    M["Check range and collision rules"]
    S["Native two-bank capture<br/>normalize input bytes"]
    V["Framing, length, optional FCS<br/>and original byte comparisons"]
    A["Accepted success verdict"]
    E["Overlay all sparse replacements<br/>and add prefix"]
    O["Native width converter<br/>optional new CRC"]
    P --> M --> V
    I --> S --> V --> A --> E --> O
    S --> E
    classDef io fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef check fill:#fef3c7,stroke:#d97706,color:#422006
    classDef store fill:#dcfce7,stroke:#16a34a,color:#14532d
    class P,I,O io
    class M,V,A check
    class S,E store
```

## Program contract

The descriptor and stream use the native splice ready/valid
contracts. Send one complete descriptor before its packet.
Each descriptor includes the tag, incoming wire length, head
and tail trim, prefix, and `PATCH_OPS` operation slots. Each
slot can address up to four consecutive retained payload
positions, with independent sparse masks for reads and writes.

| Field | Meaning |
| --- | --- |
| `edit_patch_offsets` | One 16-bit base per operation, relative to the retained payload before adding the prefix. |
| `edit_write_mask` | One four-bit replacement mask per operation. Bit `i` targets `base+i`. |
| `edit_expect_mask` | One four-bit source comparison mask per operation. Bit `i` checks `base+i`. |
| `edit_replacements` | One 32-bit little-endian replacement word per operation. |
| `edit_expect_bytes` | One 32-bit little-endian expected source word per operation. |
| `edit_crc`, `edit_crc32c` | Append a new checksum when enabled. Mode 0 selects IEEE CRC-32, mode 1 selects CRC-32C. With `INPUT_FCS=1` this mode also selects the incoming trailer check. |

Operation zero occupies the least significant field. Byte zero
is the low byte of each word. Slots with zero masks have no
effect. A write and a comparison may share a target even when
they are in different operations. All comparisons observe the
original byte before any write. Compare-only bytes are legal.
An enabled byte must fall inside the trimmed payload, excluding
the new prefix and any received trailer.

Two writes to the same position reject the program, even if
their new bytes are equal. Identical comparisons for the same
position are allowed. Conflicting comparisons reject the
metadata. The comparison logic checks original bytes as their
valid input lanes transfer. The capture
bank keeps the original bytes. Replacement bytes overlay an approved
native output, so a last-beat predicate failure cannot expose
an earlier part of the edited frame.

The status values `0–6` retain the [native meanings](fcs.md).
Code `5` also reports out-of-range comparisons, overlapping
writes and contradictory predicates. Code `7`
(`BAD_PRECONDITION`) means at least one expected byte did not
match a fully framed, correctly sized input. If `INPUT_FCS`
is enabled, a bad checksum reports `BAD_FCS` before any byte
predicate failure. Failed frames report zero output bytes.
A successful bank becomes visible after its own verdict
handshake. An earlier approved bank can keep its held output
while a later program fails.

Widths and capacities match the native splice contract. One
frame may enter while another drains. Predicate and output
selection logic grow with operation count and bus width.
Generic synthesis checks structure. Device timing requires a
target implementation.

## Compile a host descriptor

The [host compiler](../patch_program_compile.py) groups asserted
or changed bytes into sparse operation slots for the chosen
geometry. It checks the retained ranges, operation count,
duplicates, and 16-bit wire length. Its optional software
preview checks a binary capture against the original bytes and
reports the exact edited output.

```json
{
  "tag": 65,
  "wire_length": 9,
  "trim_head": 1,
  "trim_tail": 1,
  "prefix": "58",
  "expect": [{"offset": 0, "bytes": "62"}, {"offset": 2, "bytes": "64"}],
  "replace": [{"offset": 0, "bytes": "424344"}, {"offset": 4, "bytes": "46"}],
  "append_crc": true,
  "crc_mode": "castagnoli"
}
```

```sh
python3 -B patch_program_compile.py program.json --operations 3 --packet capture.bin
```

An input containing an original four-byte trailer should declare
that complete wire length and pass `--input-fcs`. Output
contains the logical descriptor and the corresponding packed
native field values.

## Checked waveform

![A failed predicate generates a verdict while the preceding approved frame holds at the output](patch-program.svg)

- **55 ns.** Tag `0x41` commits after the complete input and all
  predicates pass. The verdict waits until **155 ns** to transfer.
  The first edited beat then appears and holds through sink stalls.
- **175 ns.** The final byte of tag `0x42` fails its precondition.
  Its verdict reports `0x7`. Tag `0x41` remains on offer with
  exactly the same bytes.
- **205 ns.** Tag `0x43` reports `BAD_PATCH` for colliding write
  offsets. The old approved packet drains independently.
- **375–405 ns.** The approved program emits `XBCDeFgH` and its
  CRC-32C trailer in order. Tags `0x42` and `0x43` produce no
  output beats.

Run `make patch-test patch-lint patch-synth patch-formal
patch-waveform` from Day 10. Three profiles compare 943 packets
to a Python byte-map oracle and check independent verdict and
output stalls. Six host compiler tests check descriptor packing and
rejection boundaries. The linked fragment fixture sends the native
reassembler's output through the checked-program top with FCS
enabled. The approved frame receives two disjoint replacements
and a fresh CRC, and the corrupt sibling generates only a
verdict. The 15-edge formal harness checks bank release, failed
program isolation, and stable held output and reports. The
checked figure comes from `build/patch-program.vcd`.
