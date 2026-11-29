# Dual-stack UDP ingress policy

[`eth_dual_udp_ingress`](eth_dual_udp_ingress.sv) steers Ethernet MAC
frames to the native IPv4 and IPv6 parsers. One table maps validated UDP
flows from both families to application queues. A row can drop a flow or
distribute it across a queue group using a deterministic Toeplitz hash.
The table can be replaced atomically while either family is active.

A feed-handler lab can assign an IPv4 multicast feed and its IPv6 replay
counterpart to distinct queue groups. Within each group, packets that
share the same wire tuple keep the same queue selection. More specific
rows can admit selected UDP port ranges on a QinQ feed VLAN or deny a
misconfigured source. Software can hold the first policy's decision while
preparing the next feed session and see exactly which epoch made each
classification.

```mermaid
flowchart LR
  M["Shared Ethernet MAC input"] --> X["VLAN-aware EtherType steering"]
  X --> A["Native IPv4 UDP validation"]
  X --> B["Native IPv6 UDP validation"]
  A --> S["Round-robin validated reports"]
  B --> S
  C["Staged policy image"] -->|Commit| R["Active dual-stack policy"]
  S --> R
  R -->|Selected row and RSS shard| D["Held report and payload owner"]
  D --> E["Accepted UDP and queue ID"]
  D --> F["Denied payload drained internally"]
  style M fill:#dbeafe,stroke:#2563eb,color:#172554
  style X fill:#dbeafe,stroke:#2563eb,color:#172554
  style A fill:#ccfbf1,stroke:#0f766e,color:#134e4a
  style B fill:#ccfbf1,stroke:#0f766e,color:#134e4a
  style C fill:#fef3c7,stroke:#d97706,color:#78350f
  style R fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
  style E fill:#dcfce7,stroke:#16a34a,color:#14532d
  style F fill:#fee2e2,stroke:#dc2626,color:#7f1d1d
```

## MAC and validated packet interfaces

Use the existing 75-bit MAC beat format
`{bad, first, last, keep[7:0], data[63:0]}`, with low byte lanes first.
The splitter recognizes the EtherTypes after up to two VLAN tags, stores
the first accepted beat's timestamp, and locks each packet to one native
receiver. The default legacy splitter still uses ARP as its second client.
This optional top uses IPv6 as its second client. Other EtherTypes and
malformed prefixes increment their respective splitter counters. UDP
parser failures have one ordered report and no application payload.

IPv4 validation includes the native IP and UDP checks, accepts IPv4
options, and rejects invalid fragments. This top uses strict IPv4 UDP
checksum mode by default. Set `ALLOW_IPV4_ZERO_UDP` to permit the legacy
IPv4 zero-checksum convention. IPv6 uses the
[bounded native UDP profile](ipv6-udp-rx.md) with mandatory UDP checksum.

The classifier consumes one completed native report when its held slot is
free. Concurrent native reports alternate preference. Relative order
between families can differ from MAC acceptance order because their
validation latencies differ. `info_tick` preserves first-beat time.
Same-family packet order is preserved.

Accept a classification report through `info_valid && info_ready`.
`info_reason` carries the native validation error, policy miss (15),
policy deny (16), or successful classification (0). `info_rule_hit`
qualifies `info_rule`. `info_queue` is meaningful for admitted packets.
`info_ipv6` identifies the native format in `info_native`, with IPv4
metadata in the low 384 bits and IPv6 metadata occupying 640 bits.
`info_length` preserves the parsed UDP payload length for valid packets,
including policy rejections. `info_hash` is zero for parser errors and
retains the computed hash for policy misses. `info_epoch` records the
active generation when selection occurred.

Admitted nonempty packets stream after the report handshake. Denied
validated payload is consumed internally so its parser bank can retire.
Rejected and zero-length reports have no application beat. One shared
application stream owns a complete packet through its last handshake,
and a blocked owner can delay the other family. For independent queue
services, demultiplex that packet stream by the selected queue while
preserving its boundary. Synchronous reset abandons held ownership and
clears the table, counters, and visible outputs.

## Program a policy image

The default geometry is eight rows and eight queues. Set `ROWS` from 1
to 32, `QUEUES` from 1 to 16, and the epoch width from 1 to 32 bits.
A `cfg_valid && cfg_ready` transfer writes `cfg_rule` into the inactive
`cfg_row`. A disabled row has the enable bit clear. An invalid row,
misaligned queue group, malformed qualifier, or noncanonical network
prefix pulses `cfg_error` on the next cycle and preserves the shadow row.

A successful `commit_valid && commit_ready` swaps the complete staged
image and increments `active_epoch`. Commit takes priority over a
concurrent row write. Selection on the commit edge uses the old image.
A result already held keeps its epoch and all pins through backpressure.
The old active validity bits clear, so the next shadow starts empty.
Program the complete desired policy before each commit. Epoch saturation
rejects additional commits until reset without changing the active image.

| Rule bits | Meaning |
| --- | --- |
| 383:380 / 379:377 | Queue base / log2 queue group size |
| 376:375 | VLAN scope, 0 untagged, 1 exactly one, 2 exactly two, 3 any |
| 374:363 / 362:351 | Outer / inner VLAN identifiers |
| 350:335 / 334:319 | Inclusive UDP source port bounds |
| 318:303 / 302:287 | Inclusive UDP destination port bounds |
| 286:279 / 278:271 | Source / destination prefix lengths |
| 270:143 / 142:15 | Source / destination canonical networks |
| 14 / 13 / 12 | IPv6 family selector / drop / enable |
| 11:0 | Reserved zero |

IPv4 networks are zero-extended 32-bit addresses in these fields.
Unused VLAN identifiers must be zero. Matching compares the lower
12 TCI bits independently of PCP and DEI. Choose a group base aligned
to the group size and all selected queues within the configured count.
The most specific destination prefix wins, followed by the most
specific source prefix. The lowest row wins an exact specificity tie.
A drop row participates in the same rule precedence.

The RSS input is the family bit, source address, destination address,
source port, destination port, VLAN depth, outer VID and inner VID in that
order, most-significant bit first. IPv4 is normalized to low 32 bits of
each address. The fixed key and queue rule are in
[`eth_ip_flow_rules.sv`](eth_ip_flow_rules.sv). The queue is the group
base plus the low hash bits selected by the group size. This is a
reproducible partition over matched tuples. The implementation uses one
XOR reduction per output bit; the project does not report physical
maximum clock or line rate.

## Checked traces

![Held IPv4 policy during commit and an IPv6 report on the new epoch](dual-policy-epoch-waveform.svg)

The IPv4 report appears at 575 ns with epoch 1 and queue 3. Epoch 2
becomes active at 755 ns while the report is held. Its queue and epoch
stay unchanged. The IPv6 report first appears at 1305 ns with epoch 2
and queue 2.

![A denied packet drains internally before a neighboring VLAN is admitted](dual-policy-drop-waveform.svg)

A source-specific IPv4 rule reports disposition 16 at 2425 ns. The
validated packet is drained internally after the report transfers.
The next packet on a neighboring VLAN misses the narrow deny and
passes through a broader rule, then supplies application payload.

`make test-dual` compares 95 native held/accepted reports and one
reset-aborted report against independent byte encoders and an IP-network
policy model. The policy bench separately checks over 7,000 cycle-level
transactions at two geometries. `make formal-dual` proves bounded
commit, row precedence, queue range and publication properties.
`make lint-dual synth-dual` checks the integrated top.
`make waveform-dual` generates both figures from
`build/dual/native.vcd`.
