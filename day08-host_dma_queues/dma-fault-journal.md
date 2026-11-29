# Native AXI fault evidence and run-qualified archival

An FPGA gateway can hit a failed completion write while other queues still
serve packet replay and readback. [banked_host_dma_observed.sv](banked_host_dma_observed.sv)
captures the failed burst, the queue's committed cursors and the state of
physical AXI ownership. A host can retrieve that evidence even if it stalls
on an earlier record.

```mermaid
flowchart LR
    B0["DMA bank 0"] --> M["Native shared AXI fabric"]
    B1["DMA bank 1"] --> M
    M <--> Mem["AXI memory endpoint"]
    M -->|"Accepted owners and responses"| T["Passive transaction monitor"]
    B0 -->|"SQ and CQ cursors"| T
    B1 -->|"SQ and CQ cursors"| T
    T --> J0["Per-bank read and write journals"]
    T --> J1["Shared read and write journals"]
    J0 --> H["Run-qualified peek and ACK"]
    J1 --> H
    H --> Store["Durable host audit"]
    classDef dma fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef inspect fill:#ede9fe,stroke:#7c3aed,color:#2e1065
    classDef audit fill:#dcfce7,stroke:#15803d,color:#052e16
    class B0,B1,M,Mem dma
    class T,J0,J1 inspect
    class H,Store audit
```

## Native evidence

The observer samples the actual bank-selected AR and AW handshakes and
keeps each direction's address, declared burst size and progress. It can
record the bank's four pre-edge SQ/CQ cursors with a 64-bit cycle timestamp.
Journal flow control connects only to the host control channel.

| Kind | Journal | Witness |
| --- | --- | --- |
| 0 `READ_RESPONSE` | Bank read | First accepted non-OKAY RRESP in a native burst. |
| 1 `READ_LAST` | Bank read | RLAST disagrees with declared length. This framing evidence takes priority over RRESP on the same beat. |
| 2 `READ_UNOWNED` | Fabric read | R arrived before a read address owned its response. |
| 3 `WRITE_RESPONSE` | Bank write | A non-OKAY B transferred after an accepted AW and terminal W. |
| 4 `WRITE_PREMATURE` | Fabric write | B arrived before terminal W. The record can include an accepted AW as context. |

Read progress is the zero-based beat index. Write progress is the number
of accepted W beats before the fault edge. Burst lengths range from 1 to
256 beats when context is known. Write records use zero for both last flags.
A premature B with AW context belongs to the shared fabric journal.

The observed top uses the original [banked ownership policy](banked_dma.md).
A failed CQ write can stop its worker while peer writes continue.
Malformed R framing and premature fabric responses use the existing
coordinated memory and DMA reset. Evidence archival operates independently of
quarantine and CQ publication. Before reusing a failed ring, compare durable
submission intentions and committed CQ entries with the
[restart journal](queue_checkpoint.md) and inspect uncommitted memory side
effects at the reported address.

## Host contract

Supply a fresh nonzero `run_identity` during each synchronous hardware reset.
The journal samples that ID during reset and exposes it as `active_run`.
Archive the current run before resetting. Pending, overflow and exhaustion
bitmaps place bank b in bit 2b for read and 2b+1 for write. The fabric
occupies the highest pair. An ACK and a fresh fault on the same full queue
can retire and append on one edge. If the queue fills it retains its oldest
entries and counts each subsequent drop. The counter saturates and the per-domain
sequence stops after its largest representable value.

Send a control request with `ctl_valid/ready`. Choose the domain with
`ctl_fabric`, `ctl_write` and `ctl_bank`. Fabric queries use bank zero.
Supply the current `ctl_run`. Each held response echoes the address and
hardware run, and captures the current head sequence, entry count, drops
and exhaustion before any dequeue.

| Opcode | Fields and effect |
| --- | --- |
| 0 `PEEK` | Supply sequence zero. Reads the head record without consuming it. |
| 1 `ACK` | Supply the exact nonzero sequence of the archived head. Returns and consumes that record. |
| 2 `STATUS` | Supply sequence zero. Reads metadata without consuming evidence. |

| Status | Meaning |
| --- | --- |
| 0 | The command succeeded. |
| 1 | Invalid bank or fabric address. |
| 2 | Incorrect or zero hardware run. |
| 3 | Invalid opcode or sequence field. |
| 4 | The journal is empty. |
| 5 | Acknowledgment differs from the current head sequence. |

The payload packs `{kind[2:0], context_known, owner[BANK_W-1:0], address[63:0],
progress[8:0], burst_beats[8:0], expected_last, observed_last, response[1:0],
sq_head[31:0], sq_tail[31:0], cq_head[31:0], cq_tail[31:0], tick[63:0]}`.
Unavailable context uses zero for owner, address, progress, length and
cursors. Store the PEEK in durable storage before issuing the corresponding
ACK. The host decoder reads six hexadecimal fields per line in the order
run, fabric, write, bank, sequence, and payload.

```sh
make test-faults lint-faults synth-faults formal-faults waveform-faults
python3 -B audit_dma_faults.py build/faults/records.txt --banks 2
```

The decoder produces JSON, validates scope, and detects conflicting archive
records with the same run, domain and sequence. In the native test it
independently compares all fields with scenario expectations and measured
fault-edge timestamps from the physical AXI fixture.

## Measured native waveforms

![Bank 0 retains its failed completion while bank 1 retires past rollover.](dma-owned-fault-waveform.svg)

The host holds bank 1's earlier read-error report from 355 ns. Bank 0's
non-OKAY B transfers at 605 ns and its fatal code appears at 615 ns.
Bank 0's CQ tail stays at `0xfffffffd`. Bank 1 retires its next completion
at 855 ns, wrapping its cursor to zero while the host report remains held.
The exact acknowledgment of bank 0's evidence retires that journal head
at 1,035 ns.

![The observer attributes simultaneous unowned and premature responses to the shared fabric.](dma-fabric-fault-waveform.svg)

Unowned R and premature B are sampled together at 1,745 ns. Both native
directions quarantine and the shared journals become pending in bits 4 and
5. The host receives separate reports with reasons 2 and 4. The write report
includes the accepted AW address and queue cursors from that incident.

The independent model checks exact pins across one, three and five banks,
including simultaneous events, full replacement, held results, stale runs,
sequence exhaustion, and saturated drop counters. A 12-step bounded check
verifies head ownership, pointer and count arithmetic, and immutable
reports. Its five covers exercise exact and stale ACKs, simultaneous
events, overflow, and exhaustion. The native bench checks all five reason
codes and exact payloads across three reset runs.
