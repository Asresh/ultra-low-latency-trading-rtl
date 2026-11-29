# In-band FCS verification and packet editing

`fcs_packet_gearbox.sv` verifies a complete input packet with its
four-byte frame check sequence (FCS) still present. It strips that
trailer, edits the verified payload, and emits the result at a
different bus width. The companion shares the [spliced
gearbox](splice.md)'s two packet banks and edit path.

## Where it fits

An Ethernet MAC or capture card can deliver raw frames with their FCS
retained. Before mirroring those frames to a narrower capture engine,
select IEEE CRC-32, verify and strip the FCS, and optionally remove a
capture-only header or add an internal prefix. A framed card-to-card
transport can use CRC-32C and retain a newly computed trailer after an
edit. Both routes can share the same converter by selecting the
polynomial per descriptor. Choose this companion at an interface
that delivers the four FCS bytes and the exact wire length. Some
Ethernet MACs consume the FCS before their streaming interface. Their
payloads fit the plain splice path or the [out-of-band integrity
path](integrity.md), depending on the available metadata.

```mermaid
flowchart LR
    W["Raw wire frame<br/>payload + four-byte FCS"] --> I["Framing and length checks"]
    I --> C["Fold wire bytes<br/>IEEE or Castagnoli"]
    I --> B["Two payload banks<br/>store bytes before FCS"]
    C --> V["Ordered verdict"]
    V -- "Accepted success permits bank" --> B
    B --> E["Strip, prefix and patch payload"]
    E --> O["New width<br/>optional freshly computed FCS"]
    classDef wire fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef validate fill:#fef3c7,stroke:#d97706,color:#422006
    classDef storage fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef audit fill:#ede9fe,stroke:#7c3aed,color:#32165d
    class W,O wire
    class I,C validate
    class B,E storage
    class V audit
```

## Descriptor and ordering contract

- `edit_length` is the incoming wire byte count, including the FCS.
  It must fit in 16 bits and `MAX_FRAME`. Lengths under four are
  rejected. The four trailer bytes may span beats. The first active
  input byte may start above lane zero, with the contiguous keep
  geometry specified by the [splice path](splice.md).
- `edit_crc32c=0` selects reflected IEEE CRC-32, and
  `edit_crc32c=1` selects reflected Castagnoli CRC-32C. Both start
  with all ones, complement the final checksum and transfer the
  lowest checksum byte first. For ASCII `123456789`, the trailer
  bytes are `26 39 F4 CB` for IEEE and `83 92 06 E3` for CRC-32C.
  The input CRC folds the complete wire in byte order. The accepted
  residues before complement are `0xDEBB20E3` and `0xB798B438`.
- Trims and patch coordinates address the payload after automatic
  FCS removal. The prefix stays ahead of that payload. Setting
  `edit_crc` appends a fresh checksum of the edited bytes using the
  selected polynomial. A frame containing only its FCS can produce
  a valid output when the edit adds a prefix or a new checksum.
  Edits that would produce zero bytes or more than 65,535 bytes
  fail the descriptor check. A fresh Ethernet FCS covers exactly
  the bytes supplied to this block. Add any required MAC padding
  before this calculation if the output interface expects a complete
  on-wire frame.
- A failed frame drains through the actual `s_last`. Descriptor
  errors retain priority. On a beat, framing and capacity checks
  precede exact length, which precedes CRC verification. A report
  transfers the tag, saturated observed wire length, edited output
  length and status. Error output length is zero. Status codes
  `0–5` match the splice path, and `6` (`BAD_FCS`) means the
  trailer failed validation for the selected mode.
- A successful final beat commits its bank and creates an ordered
  report. The bank becomes visible on `m_valid` after its own
  `report_valid && report_ready` edge. An older approved bank can
  keep streaming while a later verdict waits. Edits, reports and
  output use independent ready/valid handshakes. Reset flushes
  both banks and any held report.

Ingress accepts a beat each clock while collecting a frame. Output can
transfer one beat each clock once its bank is approved. Store-and-forward
verification requires the final input beat and the report handshake
before the first output. The CRC logic folds every active byte in a
beat. Timing depends on lane width, polynomial selection and the
target's implementation of the two banks. The supplied synthesis is
a structural check.

## Checked waveform

![In-band FCS rejection followed by paced release of a verified frame](fcs-waveform.svg)

- **115 ns.** The corrupted IEEE frame tagged `0x30` reports
  `BAD_FCS`. Its bank stays empty and the payload never appears.
- **265 ns.** The correctly checked CRC-32C frame tagged `0x31`
  commits. Its edited payload becomes visible after the report
  transfers at **275 ns**. Its first five output bytes encode
  `X2B4a` and remain stable while the destination stalls.
- **295–305 ns.** The second frame tagged `0x32` commits, and
  its own report is accepted at 305 ns. Both banks are then
  approved. Tag `0x31` keeps the output until its final beat
  transfers at **475 ns**. The second bank emits the nine-byte
  IEEE payload with the original trailer removed.

Run `make fcs-test fcs-lint fcs-synth fcs-formal fcs-waveform`
from Day 10. The tests compare 900 directed and seeded frames across
8→5, 3→7, and 1→2 byte lanes. The software oracle compares the
received trailer to an independently computed checksum, then
checks edited payload and reappend bytes. The fixture also verifies
reset during a held success report, byte-for-byte output under sink
stalls, all seven verdicts, and one-bit, swapped-endian and
wrong-polynomial faults.

The bounded formal harness checks bank ownership, prior verdict
acceptance, rejected-frame isolation, and held-output stability
through 12 edges. Covers reach a bad FCS, a verified bank waiting
for its report, and a newer held verdict overlapping an older
approved output. `make fcs-waveform` regenerates the SVG from
`build/fcs.vcd`.
