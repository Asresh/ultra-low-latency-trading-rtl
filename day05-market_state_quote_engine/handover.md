# Sequence-qualified live book handover

A downstream book consumer may restart while the source keeps absorbing market data. Day 05's handover captures an exact copy of one live native instrument, retains a bounded sequence of its committed updates, and verifies the final image against the source at a specific seal edge. A restarted consumer can apply the frozen base and the tail into a new native engine. Other instruments and existing quote and diagnostic paths continue independently. [Native handover core](market_handover.sv) · [Physical book tap](market_mbo_book_core.sv)

```mermaid
flowchart LR
    N["Native order table and cursor"] --> B["Freeze pre-edge base at BEGIN"]
    N --> T["Capture committed ordered deltas"]
    S["Matching SEAL · include its native update"] --> T
    T --> P["Check native epoch and cursor after seal"]
    N --> P
    B --> R["Provisional slot rows"]
    P --> D["Verified tail and native cut checksum"]
    R --> C["Replay and verify destination"]
    D --> C
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef capture fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef result fill:#ffedd5,stroke:#ea580c,color:#431407
    class N,S source
    class B,T,P capture
    class R,D,C result
```

## Native connection and visibility

Instantiate `market_state_quote_engine_core` from `rtl.f` and compile `market_handover_crc.sv` and `market_handover.sv`. Connect the engine's `o_live`, `o_epoch`, `o_book_next` and `o_book_rows` sidebands to the observer. Connect `o_feed_commit` and `o_feed_epoch` with the same accepted instrument, opcode, sequence and normalized data fields. Each order slot comes from the actual native storage, including a canonical zero for an absent order. The handover has no ready feedback into the native core. Use the same clock and synchronous reset for both. [Optional native interfaces](market_state_quote_engine_core.sv)

Give a coordinated reset interval a fresh nonzero `run_identity`. Its first nonzero value is latched for the run. The handover advances each instrument's generation on its native snapshot begin. Generations never wrap. After the last generation is used, a subsequent rebase fences that instrument's handover until coordinated reset. Native epochs still use their configured modulo arithmetic. `available_books` combines the native LIVE state, attached run and available generation.

A BEGIN identifies a nonzero increasing transaction, bank, run, native epoch and current generation. Any higher ID presented through the BEGIN handshake is consumed, including an attempt with a rejected context. The accepted base copy reflects state immediately before that edge. A concurrent accepted update for the same bank is the first eligible delta. Peer traffic is independent of the selected cursor. A rejected native operation or unsequenced read never enters the tape.

The caller can SEAL a capture by transaction ID while the source remains LIVE. A simultaneous accepted native update for that bank is included. On the next sampling edge, the sidecar verifies the selected native epoch, generation and next cursor, and captures the authoritative post-seal table. This qualifies the historical cutoff even if a later native update or rebase has already superseded it when the terminal reply arrives. The sink verifies the row and delta data against the checksums for that cut.

Set `seal_abort` to close an owned recording with failure. Foreign seal IDs are consumed and counted while a capture is recording. Reset drops any provisional image and its pending replies. Once a transaction is sealed or has failed, it retains ownership until its terminal reply transfers.

| Status | Meaning |
| ---: | --- |
| 0 | Verified base and exact delta interval |
| 1 | Bank outside the native geometry |
| 2 | Zero or stale transaction ID |
| 3 | Run identity does not match |
| 4 | Native book unavailable, including watchdog on the seal edge |
| 5 | Stale requested native epoch or generation |
| 6 | Invalid witness, sequence gap or post-seal cursor mismatch |
| 7 | Bounded tail full before the requested cut |
| 8 | Matching operator abort |

## Output framing and checksum

Every record shares the identity tuple of transaction, bank, run, epoch and generation. All payloads hold stable while the output is blocked. Fields unused in the record are zero.

| Kind | Contract |
| ---: | --- |
| 0 HEADER | First incremental sequence and frozen identity |
| 1 ROW | One indexed slot in ascending order, including empty slots |
| 2 DELTA | One canonical committed continuous operation in exact sequence |
| 3 DONE | Terminal status, and on success the first sequence after the cut, tail length and three CRC-32 values |

A row packs present, side, price and quantity from most to least significant. A delta packs opcode, native sequence, original ID, replacement ID, side, price and quantity. Each operation preserves only the fields it uses. Side is meaningful on ADD. A replace carries its new ID and price/quantity while the receiver inherits the original side. CANCEL and EXECUTE carry their reduction. DELETE carries its ID. HEARTBEAT consumes only a sequence.

The independent base and cut CRCs cover complete slot words in ascending ID order. The tail CRC covers the complete canonical delta words in sequence order. Every word is zero-padded to the nearest byte and fed low byte first into reflected IEEE CRC-32. A consumer can reconstruct the cut from the first two streams and compare it with the independently captured native cut CRC. The bounded capacity is `TAIL_DEPTH`. When exceeded, the output finishes the frozen base and returns failure with no replayable tail. An already offered base word remains stable. An invalid BEGIN returns only a terminal failure.

## Native replay and use

The host verifier treats intermediate words as provisional. Once DONE succeeds, it checks identity, row positions, delta grammar, modular sequence continuity, base and tail checksums, and the authoritative final-image checksum. The restore compiler generates a native snapshot followed by the exact recorded delta sequence. It computes the target snapshot anchor so the next cursor after `SNAP_END` equals the source's first incremental sequence. A fresh target engine has its own epoch and run. Join the source cut identity to the target deployment record. [Image validation](market_handover_image.py) · [Restore compiler](market_handover_restore.py)

```sh
make handover-test handover-lint handover-synth handover-formal handover-waveform
make HANDOVER_SEED=42713 HANDOVER_SESSIONS=120 handover-test
python3 market_handover_restore.py build/handover/main/verified.json --cut 0 --bank 1
```

The independent scoreboard uses the existing dictionary-based market oracle and verifies the physical order rows, native cursor and every streamed frame. The tests span one-entry and odd-sized buffers, multiple banks, sequence and epoch wrap, backpressure, a same-edge native mutation at BEGIN and SEAL, a post-seal rebase, stale run and generation, native watchdog expiry, corrupt or dropped witness and reset during a held image. The compiled image is replayed into a fresh native engine and compared at its physical destination orders and cursor. The 17-edge bounded proof covers capture, exact append, output hold, qualified tails and terminal visibility, with six witness cases. Generic synthesis validates structure. FPGA timing depends on the selected geometry and carried interfaces. [Cycle and replay checker](market_handover_verify.py) · [Formal configuration](formal/handover.sby)

![Source book updates continue while a sealed historical cut waits under backpressure](handover-cut.svg)

BEGIN and a native update both transfer at 95 ns. The source accepts a peer update and continues through sequence wrap while the result sink is closed. The selected bank's fifth delta arrives at the seal at 155 ns. Verification samples that cut at 165 ns while the live bank starts a new snapshot. The sink resumes at 270 ns and the terminal result at 395 ns reports five deltas and the verified cutoff sequence.

![The cutoff stays uncertified when the native watchdog expires on the seal clock](handover-fencing.svg)

The last watchdog tick and SEAL meet at 1,265 ns. The native LIVE mask drops at that edge, so the post-seal sample fails. Terminal status 4 appears at 1,285 ns with zero certified deltas.
