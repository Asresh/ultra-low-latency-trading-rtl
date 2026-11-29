# Matched execution settlement projection

The [settlement projection](drop_copy_settlement.sv) consumes accepted
native drop-copy diagnostics and produces net signed positions and
cash debits for separate namespaces. It applies a definitive matched
fill once and reverses it once after an exact matched bust. It retains
execution fingerprints across evidence epoch changes.

A gateway can use this projection after the primary execution stream
and independent drop copy agree on a fill. If both streams replay the
fill after an evidence restart, the retained lifecycle prevents a
second position increase. A later matched bust reverses the original
effect, while a quantity or price disagreement leaves the ledger
unchanged and reports a conflict for an operator to resolve.

```mermaid
flowchart LR
    A["Primary and copy observations"] --> P["Native pair reconciler"]
    P --> M["MATCH and RESTART diagnostic filter"]
    M --> E["Validate epoch and exact execution identity"]
    E --> L["Namespace fill / bust lifecycle"]
    L --> R["Net position and cash debit"]
    L --> S["Held audit receipt"]
    classDef input fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef ledger fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef output fill:#dcfce7,stroke:#16a34a,color:#14532d
    class A,P,M input
    class E,L ledger
    class R,S output
```

## Input, epoch and retention

Connect the native diagnostic channel to the settlement input using
its normal ready/valid handshake and the same clock. Use namespace
zero for a standalone native reconciler. A partitioned source supplies
its own namespace. The settlement input consumes ordinary
diagnostics with no receipt or mutation. It acts on MATCH receipts
only if the source indicates one of the two data lanes and both full
payloads agree with a zero difference mask. A LATE incident is still
available through the native diagnostic and investigation interfaces
for separate human or host reconciliation.

The active epoch starts at zero for each namespace. A valid native
RESTART receipt advances just its namespace. A MATCH from any other
epoch is stale. Coordinate startup so that the projection sees every
restart before later matching receipts. The retained execution identity
uses namespace, venue, original session and execution ID. The current
epoch and event kind do not change the identity. Payload fingerprints
include order reference, quantity, price and side.

The design allocates table rows to namespaces deterministically.
Physical row number modulo the namespace count selects its owner.
No namespace can spend another namespace's rows. The default 12 rows
give four per namespace. Each row stays occupied after a terminal
bust so a later replay has an exact fingerprint. The bounded table
returns FULL once a namespace's storage is used. Export and reconcile
the retained execution history before resetting a production ledger.
The module has no automatic eviction.

## Lifecycle and totals

| First or next matching action | Effect |
| --- | --- |
| Fill on a new execution | Retain and add signed exposure. |
| Bust on a live execution | Require an exact fingerprint and subtract the original exposure. |
| Bust on a new execution | Retain its fingerprint and await a possible earlier fill without changing exposure. |
| Fill after an exact earlier bust | Close the lifecycle without creating exposure. |
| Repeat the established execution | Preserve existing exposure. |
| Matching streams disagree with a retained fingerprint | Report a conflict and preserve the retained exposure. |

Side zero is a buy. Position increases by the raw quantity and
cash debit increases by quantity times raw price. Side one reverses
both signs. The arithmetic uses the full unsigned product and
signed accumulators wide enough for all retained live entries.
Units come from the normalized adapters. Convert currency scales and
apply fees elsewhere before treating the projection as settled cash.

Each accepted relevant receipt carries the original key, namespace,
applied evidence epoch, resulting lifecycle state, and post-edge
position, cash debit and open fill count. All fields hold while the
receipt sink stalls. Independent comb outputs expose each current
namespace balance and the aggregate occupied row count.

| Outcome | Meaning |
| ---: | --- |
| 0 | Fill booked. |
| 1 | Live fill reversed by a bust. |
| 2 | A bust arrived before its fill and was retained. |
| 3 | A prior matching bust suppressed a fill. |
| 4 | Duplicate of the retained lifecycle or terminal fingerprint. |
| 5 | Different payload for the retained execution. |
| 6 | No free row in the addressed namespace. |
| 7 | A matched event used the wrong epoch, or a restart failed to advance it. |
| 8 | Invalid namespace or malformed relevant diagnostic. |
| 9 | Applied restart without clearing execution history. |

## Native waveform and verification

![A native replay across epoch change is deduplicated before exact bust handling](settlement-waveform.svg)

The native fixture books four units at price seven. The resulting
cash debit is 28. At 175 ns the evidence epoch advances to nine
while exposure remains live. A real replay delivered by both
native adapters produces duplicate at 295 ns. The matching bust
reverses position and cash at 415 ns. An independent bust is
retained at 535 ns and suppresses its subsequent fill at 655 ns.

`make test-settlement` compares 14,400 clocks and 7,777 receipts
across three geometries against a dictionary oracle that sums every
live execution independently. The cases include cross-epoch replays,
out-of-order busts, malformed or ignored diagnostics, exhausted
namespaces, positive and negative exposures, and long held receipts.
The linked native fixture generates exact primary and copy events
through the original RTL. `make formal-settlement` checks 14 edges and
three witnesses. `make synth-settlement` checks the generic structure.
`make waveform-settlement` regenerates the measured trace.

## Replay a sealed DCA1 capture

The [archive projector](settlement_archive.py) independently verifies
each frame and the native replay and checks the detached terminal
seal before returning any totals. It folds verified MATCH and RESTART
publications through the same lifecycle rules as the hardware.
Keep the seal in a separately trusted record. Supply the hardware
slot count to reproduce its namespace capacity.

```sh
make test-settlement-archive
python3 -B settlement_archive.py build/investigator-3/hardware.dca \
  --seal build/investigator-3/hardware.seal.json --slots 12 --include-rows
```

The JSON identifies the verified run and tape hash, per-namespace
balances and lifecycle outcomes, ignored reports, and any projection
exceptions. A capacity exception means a verified publication could
not be reflected in this bounded ledger. A conflict or stale/malformed
publication keeps existing row state and appears in the exception
count. `--evidence-limit` bounds the attached examples while the
exception total stays exact.

The replay observes diagnostics published into the native mailbox.
A public diagnostic can still be held at the capture cutoff,
so keep the actual hardware transfer log when reconciling a
partially drained downstream consumer. The projected position
describes the verified tape from its reset through the captured
terminal edge.
