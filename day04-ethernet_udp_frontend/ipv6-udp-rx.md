# IPv6 UDP receive endpoint

`eth_ipv6_udp_rx` is an optional Ethernet II IPv6/UDP MAC client. It takes the
same 64-bit byte lane ordering and ready/valid framing as the native IPv4
receiver. Two packet RAM banks allow capture and validation to run ahead while
the older packet's application interface stalls. A packet only releases payload
after its UDP checksum passes and the application accepts its ordered report.

A market-data lab can run an IPv6 multicast replay network alongside the
existing IPv4 feed environment. An upstream MAC/EtherType demultiplexer can
send EtherType `0x86DD` to this client and use the report's destination IPv6
address, UDP port and VLAN context to identify the feed. The application can
compare first-beat timestamps and invalid-frame dispositions against its
capture. Multicast subscription, destination filtering and failover remain
functions of the surrounding system.

```mermaid
flowchart LR
    MAC["64-bit MAC receive<br/>first, last, keep, bad"] --> Input["Bank selection<br/>first-beat timestamp"]
    Input --> A["Bank A<br/>frame store and parser"]
    Input --> B["Bank B<br/>frame store and parser"]
    A --> Order["Ordered retirement"]
    B --> Order
    Order --> Info["IPv6 and VLAN report"]
    Order --> Output["Validated UDP payload"]
    Info -- "Accepted OK report" --> Output
    style MAC fill:#dbeafe,stroke:#2563eb,color:#172554
    style Input fill:#dbeafe,stroke:#2563eb,color:#172554
    style A fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style B fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style Order fill:#ede9fe,stroke:#7c3aed,color:#32165d
    style Output fill:#fef3c7,stroke:#d97706,color:#78350f
```

## Wire rules and timing

- The 75-bit MAC beat packs `{bad, first, last, keep[7:0], data[63:0]}`.
  Earliest wire bytes occupy the low lanes. Preamble and FCS are handled by
  the MAC. The last beat must have a nonempty contiguous low-lane keep mask
  and interior beats use all eight lanes. Malformed or oversized input drains
  through the next accepted last beat before the request reports.
- Supported Ethernet framing includes untagged, one VLAN tag, and two VLAN
  tags with TPID `0x8100` or `0x88A8`. The first beat samples `timestamp`.
  Declared IPv6 packet bytes must fit the captured frame. The normalized MAC
  input may include padding up to the 60-byte minimum frame size.
- IPv6 extension processing accepts at most one Hop-by-Hop Options header in
  first position and one Destination Options header before UDP. The parser
  bounds the aggregate extension bytes and walks option TLVs in wire order.
  Pad1 consumes one byte. A length-bearing option must fit its own header.
  PadN and unrecognized skip-action options are ignored after these checks.
  Other option actions cause a drop report. [RFC 8200, §4.2](https://www.rfc-editor.org/rfc/rfc8200.html#section-4.2)
- UDP length must match the IPv6 bytes remaining after extension headers.
  The checksum includes both full IPv6 addresses, the 32-bit upper-layer
  length, Next Header `17` and the declared UDP segment. For an odd segment,
  the trailing byte is the high byte of a zero-padded word. An all-ones
  checksum can validly encode a computed zero. A zero wire checksum always
  drops. [UDP](https://www.rfc-editor.org/rfc/rfc768.html) · [RFC 8200, §8.1](https://www.rfc-editor.org/rfc/rfc8200.html#section-8.1)
- Fragment and No Next Header have explicit dispositions. The client handles
  ordinary UDP datagrams with 16-bit lengths. Fragment reassembly, Routing,
  AH/ESP, jumbograms, UDP zero-checksum tunnel modes, ICMP and NDP are outside
  the supported receive profile. [IPv6 jumbograms](https://www.rfc-editor.org/rfc/rfc2675.html) · [UDP tunnel checksum modes](https://www.rfc-editor.org/rfc/rfc6935.html)
- Each completed MAC frame yields one report in capture order. Rejected
  frames and accepted zero-length datagrams retire on report transfer.
  A nonempty accepted datagram owns its RAM until its final application beat
  transfers. A following report waits for that beat, even if its bank is
  already validated. Both banks full deasserts MAC ready. A source must
  preserve the offered beat under backpressure and supply a packet boundary.
- Reports and payload beats are stable while blocked. A synchronous
  active-high reset abandons partial frames and held outputs and resets
  bank ownership. The backing RAM is only observable through a newly
  captured and validated packet.

The default geometry is `MAX_FRAME=1536` bytes and `MAX_EXT_BYTES=128`.
Set the latter to zero to accept direct UDP only. The checksum and payload
scans issue one aligned eight-byte word per cycle after the initial RAM
read; each option adds a bounded sequential TLV lookup. The receiver stores
the packet before validation, so report latency includes frame capture plus
the scan. The two banks absorb limited bursts and support overlap. The
implementation does not claim a placed-and-routed line rate.

## Report format

| Bits | Meaning |
| --- | --- |
| 639:632 | Disposition |
| 631:624 / 623:616 | Base header Next Header / currently resolved Next Header |
| 615:608 | Hop limit |
| 607:576 | Version, traffic class and flow label in IPv6 header order |
| 575:512 | Timestamp from first accepted MAC beat |
| 511:464 / 463:416 | Destination / source MAC |
| 415:288 / 287:160 | Source / destination IPv6 address |
| 159:144 / 143:128 | UDP source / destination port |
| 127:112 / 111:96 | UDP payload bytes / MAC frame bytes, clamped on oversize |
| 95:80 / 79:64 | Outer / inner VLAN TCI |
| 63:48 / 47:32 | IPv6 declared payload bytes / validated extension bytes |
| 31:16 | UDP wire checksum |
| 15:2 / 1:0 | Reserved zero / VLAN depth |

Only disposition and timestamp are required for rejected frames. Other
fields show parsing progress. A successful report has all fields populated
where applicable. Accepted nonempty data uses low-lane-first
`payload_data`, contiguous `payload_keep`, and explicit first and last.

| Value | Disposition |
| --- | --- |
| 0 | Accepted UDP |
| 1 / 2 / 3 | Invalid stream framing / MAC error / frame limit |
| 4 / 5 / 6 | EtherType rejected / VLAN depth exceeded / short Ethernet header |
| 7 / 8 / 9 | IPv6 version / IPv6 length / fragmented receive profile |
| 11 | Non-UDP or unsupported Next Header |
| 12 / 13 / 14 | UDP length mismatch / checksum mismatch / zero checksum |
| 48 / 49 / 50 | Invalid extension length / unsupported order / extension budget exceeded |
| 51 | IPv6 option action requires discard |
| 52 / 53 | No Next Header / zero-length Hop-by-Hop jumbogram profile |

If input faults coexist, invalid stream framing precedes MAC error and
frame limit. Protocol validation reports the first failing stage.

## Reproduce the checked traces

![Two IPv6 frames captured before the first report and payload retire](ipv6-ownership-waveform.svg)

Both banks are occupied by 285 ns. The first report is offered at 335 ns
and remains stable until it transfers at 735 ns. The application stalls the
first payload, and the stacked-VLAN frame's report appears only when the
first packet retires. Its two option headers total 16 bytes.

![Bad checksum report with no data followed by valid UDP frames](ipv6-validation-waveform.svg)

The corrupted stacked-VLAN frame reports checksum disposition `0x0D` at
1465 ns and retires without any payload. The following empty UDP datagram
also retires by report. A later valid one-byte datagram reaches the
application with both boundary flags.

`make test-ipv6` generates byte-level expectations with the independent
Python encoder and decoder and runs its 270 input frames through actual RTL.
The fixture checks good reports byte-for-byte, including 128-bit addresses
and VLAN tags, and tests mandatory checksums, malformed frames, bounds,
variable stalls, ordered RAM ownership, timestamp rollover and reset during
partial capture or publication. `make waveform-ipv6` regenerates the two SVGs
from `build/ipv6/native.vcd`. `make formal-ipv6` checks bounded ownership,
held report and payload stability over 24 clocks, then checks guarded parse
offsets in a single bank for 30 clocks.
`make lint-ipv6 synth-ipv6` checks the synthesizable implementation. Use
[`rtl_ipv6.f`](rtl_ipv6.f) to build the optional client.
