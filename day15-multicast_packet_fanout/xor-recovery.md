# CRC-qualified local parity recovery

The [XOR recovery engine](multicast_xor_recovery.sv) reconstructs one missing packet from a bounded cohort. Each original supplies its own declared length and payload CRC. The parity packet contains the bytewise XOR of the originals padded to the longest declared length. The engine verifies the reconstructed packet's original CRC and its zero-padded tail before offering a single repaired byte.

An operator of a proprietary multicast distribution fabric can add a small parity cohort alongside its sequenced data stream. A receiver with exactly one lost packet can repair it locally while retaining ordinary NACK repair for missing parity or multiple losses. In the [native integration fixture](tb_native_multicast_xor.sv), the real receiver buffers sequence 7 behind missing sequence 6. A validated local reconstruction enters the receiver's native packet assembler and permits it to deliver 6 before 7. This is a local framing contract for an owned sender and receiver.

```mermaid
flowchart LR
    M["Generation, first sequence, lengths and CRCs"] --> S["Bounded private cohort storage"]
    A["Original packets"] --> V["Shape, sequence and CRC intake"]
    P["Padded parity packet"] --> V
    V --> S
    S --> X["XOR the one missing member"]
    X --> C["Check original CRC and padded tail"]
    C --> L["Held recovered packet"]
    L --> Q["Native ordered receive window"]
    C --> R["Tagged completion"]
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef repair fill:#fce7f3,stroke:#be185d,color:#500724
    classDef sink fill:#dcfce7,stroke:#15803d,color:#052e16
    class M,A,P source
    class V,S,X,C repair
    class L,Q,R sink
```

## Manifest and validated intake

A successful configuration transfer installs a fresh cohort and advances the nonwrapping generation. It requires the exact active generation, a sequence interval that fits within the configured width, and positive member lengths no larger than `MAX_BYTES`. Member zero occupies the low length and CRC slices. The highest CRC slice belongs to parity. Parity length equals the maximum member length. The previous cohort's presence bits clear when the new generation becomes active.

Frame intake has a header followed by ready/valid body beats. Originals use indices zero through `MEMBERS-1` and sequence `first_sequence + index`. Parity uses index `MEMBERS` and the original first sequence. Each header carries the installed generation and a report tag. Invalid or duplicate headers return a receipt without opening a body upload. An accepted header opens the body channel. Only nonzero contiguous low-byte keep masks are valid, with every lane present on nonterminal beats. The terminal beat must end at the declared length. The incoming checksum uses standard reflected IEEE CRC-32 over those valid bytes. `body_abort` ends a partial upload and leaves the member unpublished.

All member ownership lives in one bounded cohort. A CRC or shape failure does not expose partial content or consume the slot. A duplicate of a published index is reported without overwriting its bytes. Resolve transport retransmission policy before the intake adapter. The manifest is trusted control data. CRC checks accidental corruption and does not authenticate a sender.

## Local reconstruction and ordered handoff

A recovery request qualifies whether the installed generation has exactly one absent original and one validated parity packet. The scan XORs received members one physical word per clock up to the declared parity length. It retains the candidate in private storage. Every candidate byte after the missing member's declared length must be zero. The original CRC independently checks the complete unpadded candidate.

A successful candidate transfers ready/valid beats with first, last, byte keep, sequence and cohort generation. Backpressure holds the entire offer. The missing member's presence bit and success receipt publish only on the final transfer. Feed the packet to the [native assembler](multicast_receive_assembler.sv) with the correct receiver epoch, session and original application tag. If native ordering or peer ownership changes, fence that connection with the same management boundary used for other packet sources.

| Verdict | Value |
| --- | ---: |
| Accepted frame or completed repair | 0 |
| Stale or unconfigured generation | 1 |
| Invalid member index or sequence | 2 |
| Member already present | 3 |
| Invalid keep, length, or terminal boundary | 4 |
| Frame CRC mismatch | 5 |
| Body upload aborted | 6 |
| All originals already present | 7 |
| More than one missing original | 8 |
| Parity absent | 9 |
| Candidate CRC or padded tail contradicts manifest | 10 |

Configuration has its own status codes for success, stale generation, invalid geometry and generation exhaustion. Valid configuration takes precedence over recovery and new frame intake on a shared edge. There is at most one active frame upload or repair. Configuration, frame and recovery receipts have independent held outputs. Reset clears all published membership and starts a new controlled interval.

## Checked native waveform

![Verified local parity releases sequence six and the already buffered sequence seven](docs/xor-repair.svg)

A recovery request transfers around 195 ns while the native expected sequence is still six. The verified five-byte packet is offered from 225 ns and its final beat transfers at 255 ns. At 265 ns the native ordered receiver clears the gap. Repaired sequence six transfers at 315 ns. Sequence seven follows at 365 ns.

```sh
make test-xor
make XOR_SEED=81377 XOR_GROUPS=100 test-xor
make lint-xor synth-xor formal-xor xor-waveform
```

The [byte-domain oracle](multicast_xor_vectors.py) builds absolute expected packets with Python's standard CRC. Three geometries compare each held frame verdict, exact reconstructed byte, terminal status and membership bitmap. The tests include parity with its own valid CRC but a wrong candidate payload or padded suffix, invalid lengths, missing parity, input abort and generation exhaustion. The [bounded tasks](formal/xor_recovery.sby) check stable output, storage ownership and representative covers through 16 edges. Default generic synthesis gives 13,270 cells. Clock frequency and mapped packet memory depend on the device. [Pin bench](tb_multicast_xor_recovery.sv)
