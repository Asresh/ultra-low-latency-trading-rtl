# Passive packet recording to a native replay tape

The [live recorder](replay_live_recorder.sv) observes already-transferred 64-bit packet beats and seals complete packets into the repository's existing TRP1 tape format. It can collect a second image while a host drains the first. The receiver never waits for the recorder. Accepted records retain the tick, tag, lane mask, payload, and exact packet end.

A feed gateway can arm this tap on a selected session before reproducing a decode failure. A tapped ready/valid stream supplies one sample per actual transfer. The tap saves complete tagged packets and reports whether its depth or sample validity caused losses. Export the exact image, audit the file with the [existing codec](replay_format.py), and load it into the native replayer to reproduce message framing, timing and sink stalls. A nonzero reported loss means the sealed image represents only the successfully retained packets.

```mermaid
flowchart LR
    O["Native completed transfer + tick + framing"] --> F["Tag qualification and shape checks"]
    F --> D["Private tentative packet prefix"]
    D -->|"Terminal beat commits count and CRC"| A[("Recording bank")]
    H["ARM, SEAL, EXPORT and RELEASE"] --> A
    H --> B[("Peer sealed bank")]
    A --> X["128-bit TRP1 words"]
    B --> X
    X --> V["Host CRC / shape check"]
    V --> R["Native replay image"]
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef capture fill:#fce7f3,stroke:#be185d,color:#500724
    classDef export fill:#dcfce7,stroke:#15803d,color:#052e16
    class O,F input
    class D,A,B,H capture
    class X,V,R export
```

## Sampling and rollback

Present `sample_valid` only for an observed clock-edge transfer. If the source uses ready/valid, drive this strobe with its handshake. Present explicit first and last on every packet, which may both be set on a single beat. The recorder does not drive a ready signal. Apply the filter only on the first beat, where `sample_tag & ctrl_mask` must equal `ctrl_filter`. Selected packet tags must remain constant until last.

Ticks are unsigned absolute source time in a consistent unit. A selected beat's offset is `sample_tick - ctrl_origin`. It must fit in 32 bits and be at least the preceding tentative or committed offset. Beats use contiguous low byte lanes. Nonterminal beats must use all eight lanes. The last beat can be short. Capture normalizes unused data lanes to zero.

The recorder uses a provisional count, cursor and CRC while a packet is open. A valid last beat publishes them to the committed image. Bad keep, a changed tag, decreasing or out-of-range time, or depth exhaustion drops the entire tentative packet. A new explicit first can resynchronize and discard an unfinished selected packet. The new packet is evaluated independently, so both losses can be counted on one edge. A stray non-first beat without packet context increments the unframed counter. Filtered packets, dropped selected packets and stray beats have separate saturating counts.

## Bank control and file output

A control transfer needs `ctrl_valid && ctrl_ready`. The reply holds its tag, bank, status, resulting generation/state, committed count, loss counters and CRC until accepted. Each successful ARM increments one bank's generation and resets its stored image and counters. All commands require the selected bank's exact current generation. Zero all origin/filter/mask fields outside ARM. Unsampled records and counters observed on INSPECT are the pre-edge committed state. ARM takes effect on the next sample edge. SEAL and ABORT take precedence over sampling on their accepting edge.

| Opcode | Contract |
| ---: | --- |
| 0 · ARM | Start a free bank at the supplied origin and canonical filter. Only one bank can record at a time. Use a zero mask/filter to select all tags. |
| 1 · SEAL | Freeze the active image and count any selected partial packet as dropped. Preserve all earlier complete packets. |
| 2 · EXPORT | Begin readout of a sealed image. One export runs at a time. Its header and output words stay stable under backpressure. |
| 3 · RELEASE | Free a sealed bank for a later ARM. The last generation and diagnostics remain queryable until reuse. |
| 4 · ABORT | Stop recording, discard the open packet and free the bank without publishing an image. |
| 5 · INSPECT | Return the committed state with no side effect. |

Status values are 0 accepted, 1 invalid operation or fields, 2 stale generation, 3 busy, 4 wrong bank state, and 5 exhausted generation. Export starts with one little-endian 16-byte TRP1 header and continues with the existing 16-byte beat format. The CRC covers each committed beat word in order using reflected IEEE CRC-32. An empty image transfers just the flagged header and returns to SEALED. Export is nondestructive. The opposite bank can record and seal while a header or record is held. Reset discards unfinished work and starts a new identity interval.

## Pin-level waveform and round trip

![Bank one commits an independent image while bank zero's header is stalled](live-recorder-waveform.svg)

At 215 ns bank zero seals three complete words and reports seven selected losses, including an unfinished packet. Its export header is visible at 225 ns. Bank one arms at 245 ns and seals its own single-word image at 265 ns before the first export resumes. The second export begins at 325 ns.

```sh
make test-live-recorder
make RECORDER_SEED=80717 RECORDER_CYCLES=1700 test-live-recorder
make lint-live-recorder synth-live-recorder formal-live-recorder live-recorder-waveform
```

The [packet-list oracle](replay_recorder_vectors.py) compares all pin outputs, including the native binary header/body and held replies, over single-entry, non-power-of-two and default geometries. Actual exported images are independently validated and a multibeat tape is replayed for two passes through the existing native scheduler, with its accepted bytes and per-beat timing checked. The [bounded proof](formal/live_recorder.sby) verifies bank ownership, held payload stability and complete-packet publication through 14 edges. Generic synthesis of the default recorder produces 14,388 cells. Device timing and mapped memory use remain unmeasured. [Pin bench](tb_replay_live_recorder.sv)
