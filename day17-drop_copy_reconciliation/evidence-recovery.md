# Ordered evidence ingress and exact overlap recovery

[drop_copy_ordered_partitions.sv](drop_copy_ordered_partitions.sv)
combines an ordinal-tagged intake gate with the existing partition
reconciler. The gate tracks each primary or copy stream independently.
It filters transport replay before the native matcher sees an event.
The native matcher still pairs executions by their full identity, and
the settlement projection still owns fill and bust balances.

## Where it fits

A recovery adapter can replay normalized execution observations after
an interrupted primary capture while a separate drop copy continues.
Give each adapter stream a stable absolute ordinal and attach each
connection with a new generation. An exact repeated record can be
verified without staging that fill again. If the same source reuses an
ordinal with a changed execution reference, quantity or price, the gate
retains both evidence words and quarantines only that stream. Another
account can keep reconciling. To recover, the adapter proves the
required overlap before the native pipeline sees later observations.

```mermaid
flowchart LR
    P["Primary adapter<br/>generation and ordinal"]
    C["Copy adapter<br/>generation and ordinal"]
    G["Independent stream cursors<br/>and exact retained history"]
    H["Host attach<br/>expected and new generation"]
    R["Held receipt<br/>retained and observed words"]
    N["Native namespace reconciliation"]
    S["Matched fill / bust settlement"]
    P & C --> G
    H --> G
    G --> R
    G -- "Next original observation" --> N
    N --> S
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef verify fill:#fef3c7,stroke:#d97706,color:#422006
    classDef ledger fill:#dcfce7,stroke:#16a34a,color:#14532d
    class P,C,H input
    class G,R verify
    class N,S ledger
```

## Transport identity and continuity

The input stream is identified by namespace and physical source.
Packed lane 0 is primary and lane 1 is copy. For stream observation
buses, index `2 × namespace + source` selects the low-to-high slice.
Each event carries a connection generation, an absolute source
ordinal, and the original 74-bit native reconciliation key and
89-bit payload. The ordinal orders the adapter's normalized evidence
stream. It can differ between primary and copy for the same execution.
An upstream adapter assigns contiguous ordinals to the observations
it presents to this gate.

Every stream has two next values. `committed_next` advances only after
the original observation transfers into the native reconciler.
`socket_next` may be earlier during overlap verification. The
first attach supplies the initial cursor. Subsequent attaches keep
the native handoff cursor and exact key/payload history. They can
request the current cursor or rewind within the retained window.
Both lanes have their own one-entry native offer and audit receipt,
so a held primary offer leaves the copy gate free to process input.

A record at the current live cursor takes the native path. A retained
record at the requested replay cursor must match every bit before that
cursor advances. A repeat behind the replay cursor can be checked
without moving either cursor. Such overlap records consume no native
table slot. Preserve original normalized key and payload bytes on
retransmission, including the key's evidence-epoch field. A transport
generation change is separate from the native `s_epoch_*` operation.

An ordinal beyond the socket cursor quarantines the stream. A
conflicting retained repeat also records the earliest position that
requires verification. If an attach already owes earlier overlap,
that earlier requirement is retained. A new generation can clear the
quarantine only by requesting a start at or before the required
position. The gate then checks the retained overlap in order through
the original native handoff cursor. A replayed ordinal older than
the exact history returns an expired receipt and remains locally
unproven.

## Interfaces

Transfer every channel on `valid && ready` at a rising edge. Sources
hold their record through backpressure. Hardware reset clears stream
state, retained evidence and held receipts. Coordinate persistence
and adapter fencing before reusing generation and ordinal spaces.
The all-ones ordinal is an exhausted next-cursor sentinel.

| Interface | Contract |
| --- | --- |
| Evidence records | `s_valid/s_ready` and packed namespace, generation, ordinal, native key and payload. |
| Native input | In the standalone gate, `o_valid/o_ready` and packed namespace, key and payload. The integrated top connects them to the original partition inputs. |
| Attach | `c_valid/c_ready` with namespace, source, expected generation, strictly larger new generation, start ordinal and caller tag. An attach targeting a held native offer reports busy. |
| Attach receipt | `ctl_valid/ctl_ready` with status, echoed namespace/source/tag, current generation, committed next ordinal and oldest retained ordinal. |
| Evidence receipts | `report_valid/report_ready/report_words` preserve the independent ordering of each physical source. |
| State | `quarantined` and `replay_required` are per stream. `generations`, `committed_next`, `socket_next` and `required_start` expose the reconnect context and bounds. |

Each evidence receipt packs status, namespace, generation, supplied
ordinal, expected ordinal, retained evidence, and observed evidence
from high to low. Each 163-bit evidence field is `{key,payload}`.
The expected ordinal reflects the decision edge. Retained evidence is
included only when an exact historical comparison was made.

| Evidence status | Meaning |
| --- | --- |
| 0 `FORWARDED` | The next original record entered the native reconciler. |
| 1 `REPLAY_CHECKED` | The exact record advanced the socket overlap cursor. |
| 2 `DUPLICATE` | A retained historical record matched behind that cursor. |
| 3 `CONFLICT` | A retained record changed. The stream is quarantined and requires overlap. |
| 4 `GAP` | An ordinal jumped ahead of the socket cursor. The stream is quarantined. |
| 5 `EXPIRED` | The requested historical ordinal is outside exact retention. |
| 6 `STALE` | The connection generation is zero or differs from the attached generation. |
| 7 `FENCED` | The stream is already quarantined. |
| 8 `BAD_NAMESPACE` | The namespace does not exist. |
| 9 `EXHAUSTED` | The stream reached the all-ones next cursor. |

Attach statuses are applied (`0`), invalid namespace (`1`), invalid
generation (`2`), held native offer (`3`), start outside the available
range (`4`), and skipped required overlap (`5`). Generation numbers
increase without wrapping. History depth covers the intended verified
reconnect rewind. The ordered gate retains state over connection
changes. For cold recovery, durably record source cursors and coordinate
adapter restart using the separately retained order and settlement
evidence. The [settlement checkpoint](settlement-checkpoint.md) stores
settlement lifecycles. Its format does not carry this gate's volatile
per-source history.

## Checked native waveform

![A changed source ordinal fences one stream, then an exact replay permits the next matched bust](evidence-waveform.svg)

- **175 ns.** The first primary/copy fill pair books four units and a
  cash debit of 28. An exact primary repeat receives `DUPLICATE`
  at **195 ns** without producing a native event.
- **215 ns.** A changed repeat quarantines namespace 0's primary
  stream. A request to reconnect from ordinal 11 reports skipped
  overlap at **255 ns**. Namespace 1 still books its own fill at
  **325 ns**.
- **345 ns.** The affected stream attaches generation 2 at ordinal 10.
  A delayed generation-1 record reports `STALE` at **365 ns**.
  Exact replay of ordinal 10 clears the required overlap at
  **385 ns**. Native settlement reverses the original four units
  once, after the two valid bust observations, at **455 ns**.

Run `make test-evidence lint-evidence synth-evidence formal-evidence
waveform-evidence`. Three seeded geometries compare 11,445 native
interface cycles with an independent dictionary/window model.
The linked fixture drives actual normalized fill and bust records
through the partition reconciler and settlement projector using the
new ingress. The 13-edge proof checks stable offers and receipts,
cursor accounting, retained-window bounds, and reconnect fencing.
The SVG is rendered from `build/evidence-native.vcd`. Generic
synthesis checks structure, while device timing requires placement
and routing.
