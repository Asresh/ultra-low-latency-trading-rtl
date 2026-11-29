# Peer-scoped multicast repair

An internal feed distributor can retain a recent multicast window for a
book builder, recorder, or replay consumer. Two receivers may notice the
same missing packet. A single journal read can satisfy both requests,
while a receiver with an intact stream need never see a repair duplicate.
The repair journal adds a bounded coalescer and a private one-shot cursor
alongside the original live cursors.
[multicast_repair_journal.sv](multicast_repair_journal.sv)

```mermaid
flowchart LR
    S["Normalized feed packets"] --> J["Native retained journal"]
    J --> L["Original live cursors"]
    N["Peer-scoped NACK"] --> C["Validate session and batch by epoch and sequence"]
    C --> Q["Dedicated one-shot seek"]
    Q --> J
    J --> B["Capture one complete repair or exact gap"]
    B --> D["Independent offers only to requested peers"]
    P["Trusted peer-session context"] --> C
    P --> D
    classDef source fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef state fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef endpt fill:#fef3c7,stroke:#d97706,color:#451a03
    class S,N,P source
    class C,Q,J,B state
    class L,D endpt
```

## Request and coalescing contract

A NACK transfers on a rising edge with `n_valid && n_ready`. It carries
a peer, that peer's current session, the journal epoch, one sequence and
a caller tag. The surrounding adapter supplies trusted, synchronized
`peer_enabled` and `peer_sessions` values. Authenticate and map network
requests before driving this interface. Peer zero uses the low packed
slice. Use a fresh nonzero session identity when a peer is reassigned.
A publisher can supply a fresh journal epoch on coordinated reset.

The table admits only sequences published before the NACK edge. Each
batch opens a bounded coalescing interval. Requests for the same journal
epoch and sequence can join while the batch is still pending. A repeated
request from the same current peer keeps its original tag and is reported
as duplicate. A request from a new peer on the launch edge can still
join. Once a seek is published, its audience can only shrink, and a new
peer may start a later batch. Selection rotates between eligible entries.

The held NACK receipt contains status and echoes the peer, session, epoch,
sequence and tag, from high to low. Admission status describes the
request edge. A subsequent peer change can still remove a queued request.

| Receipt status | Meaning |
| ---: | --- |
| 0 | A new batch owns this request |
| 1 | The peer joined an existing pending batch |
| 2 | A pending or active batch already owns this current peer's request |
| 3 | Invalid peer index |
| 4 | Peer disabled or session invalid |
| 5 | Journal epoch mismatch |
| 6 | Sequence has not yet been published |
| 7 | Table full, request may be retried |

A pending batch with no current requesting peers is reclaimed. The
`queued` count includes the active batch until its outstanding repair
offers have drained. Each peer's available reply queue and transport
credit are supplied through its repair ready bit.

## Native booking and delivery

The repair journal instantiates the existing
[sequenced journal](replay_journal.md) with its live ports in low slices
and one private port after them. Live configuration can address only
the original live ports. A repair seek takes priority over a new live
configuration command until the seek transfers. Held live configuration
replies are buffered separately from repair completion. Existing live
frame and gap transfers use the original interfaces and continue while a
repair is held.

The private port reads a single frame or gap on each successful seek,
then automatically detaches after its final transfer. Journal eviction
can produce a miss after a NACK already joined. The private cursor
returns the missing sequence and the first sequence available at the
gap edge. An addressed frame that was already pinned survives retention
eviction using the native journal's existing slot ownership rules.

The coordinator captures the entire frame and presents one atomic repair
record per current requesting peer. Receipt backpressure is independent
among those peers. No other peer sees a repair-valid bit or payload.
Consume only `m_valid && m_ready && m_applicable` for transmission. A
session change can make a held result obsolete without changing its
payload, and an obsolete offer stays inapplicable until drained. The
adapter acknowledges a stale offer to return capacity and sends no
packet for that offer. Once the adapter accepts a current repair record,
it owns serialization to the recorded peer session. A held recipient can
delay the next repair batch while live outputs keep operating.

Each repair record is packed from high to low as follows.

| Field | Meaning |
| --- | --- |
| Status | 0 packet, 1 retention miss, 2 failed or malformed backend response |
| Session, epoch, sequence | Original requesting session and exact journal identity |
| Resume | First available sequence for a miss, zero otherwise |
| Request tag | Requesting peer's first tag in this batch |
| Packet tag, beat count | Original tag and number of accepted journal beats for a packet |
| Keep vector, data vector | Beat zero in low slices, higher unused beats and unused byte lanes zero |

For a miss or backend fault, packet tag, beat count and vectors are zero.
The gap is sent only to the addressed peers. A consumer can use the
reported resume boundary to choose retained catch-up or a fresh upstream
snapshot. The coordinator never seeks or replays later sequences for the
same request without another NACK. Reset drops unresolved requests,
mailboxes, journal contents, and output offers together.

## Checked waveforms

![A private single read serves two requesting peers and a stale hold is waived](docs/repair-waveform.svg)

Peer 0's NACK transfers at 34 ns and peer 1 joins at 38 ns. The duplicate
from peer 0 transfers at 50 ns and does not create another read. The
single private seek transfers at 58 ns while a live configuration receipt
is held. Only peers 0 and 1 have an offer at 66 ns. Peer 0 accepts the
packet at 70 ns. Peer 1's session changes at 72 ns while its offer is
held. The original record remains visible but inapplicable through its
drain at 86 ns.

![A private gap returns the retained boundary only to the requester](docs/repair-miss-waveform.svg)

Peer 0 requests old sequence 10 at 142 ns. The journal's oldest retained
sequence is 14. The private seek transfers at 166 ns and the gap arrives
at 174 ns. Only peer 0 receives the miss, with sequence 10 and resume 14.

`make test-repair` runs the actual native journal and compares 11,601
exact cycles across one, three and four repair peers against independent
Python batching and journal state. The three profiles produce 959 private
seeks, 762 qualified outcomes including 489 misses, 153 waived offers,
and 1,513 live packet deliveries. The direct backend test checks a failed
seek, a wrong sequence, excess beats, a malformed gap and canonical
packet masking. `make formal-repair` checks held fields, fence stability
and payload isolation through 14 bounded edges, with four covers.
Use `make waveform-repair` to regenerate both measured traces. Generic
synthesis checks structure at the default geometry.
