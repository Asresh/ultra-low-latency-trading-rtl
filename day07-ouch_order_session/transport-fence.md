# Generation-fenced OUCH transport

`ouch_transport_fence.sv` sits between a TCP adapter and the
native `ouch_order_session` byte boundary. It requires a
generation on each adapter receive record, independently checks
its position in the byte stream, and stamps each transmitted
record with its socket generation and byte offset. The existing
Soup framing, exact replay, order table and command journal keep
their native authority.

## Where it fits

A TCP adapter might recycle a connection object while an ingress
DMA queue still holds data from the old socket. Suppose the first
five bytes of a replacement Login Accepted packet have already
arrived when a delayed completion from the old socket reaches
the same FPGA port. Without a per-record identity, old bytes can
appear to complete the new packet. With this block, the adapter
stamps the completion when it first binds to a socket. The
generation mismatch consumes a local receipt without advancing
the new stream. The original OUCH replay logic still reconciles
the new connection against the committed session cursor.

```mermaid
flowchart LR
    D["TCP adapter DMA<br/>generation and byte offset"]
    R["Check RX stream continuity"]
    C["Generation fence<br/>open, cut, fence ack"]
    S["Native Soup RX/TX"]
    L["Native OUCH replay and order ledger"]
    T["TX buffer<br/>stamped original generation"]
    D --> R --> S
    S --> T --> D
    S <--> L
    C --> R & T
    C <--> D
    classDef transport fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef control fill:#fef3c7,stroke:#d97706,color:#422006
    classDef native fill:#dcfce7,stroke:#16a34a,color:#14532d
    class D,T transport
    class R,C control
    class S,L native
```

## Connect and close

All interfaces use the native clock. An adapter coming from a
different clock domain needs a crossing ahead of this block. Beat
data starts in lane zero and uses a nonempty low-lane keep prefix.
A valid payload stays stable until the associated ready handshake.

| Management operation | Required state and action |
| --- | --- |
| 0 `OPEN` | Supply the last known generation while down. The block increments it, resets its byte counters, and exposes the new active transport to the core. The first open expects generation zero and returns one. |
| 1 `CUT` | Supply the active generation. The core sees link down from the next cycle. The stage flushes its receive slot, retains any already exposed adapter TX beat, and raises a generation-tagged close request. |
| 2 `FENCED` | Supply the generation being closed after the adapter accepted the close request and any held TX beat was consumed. The adapter confirms that it detached the old socket and settled any remaining local records. This permits another open. |

The `ctl_*` receipt returns the operation, status, current
generation and resulting state. States are down (`0`), active
(`1`) and fencing (`2`). Statuses are applied (`0`), unknown
operation (`1`), stale generation (`2`), bad state (`3`), wait
for adapter (`4`), and exhausted generation (`5`). A close
request and the held TX beat can transfer on the same edge as
`FENCED`. The native link stays low across the closed interval.
The generation counter stops at its maximum. Coordinate an
adapter flush before FPGA reset so a fresh time-zero generation
cannot match a record from an earlier hardware boot.

Connect `core_up` to the session's `transport_up` and its
`close_transport` to `core_close`. For a native-requested close,
the fence first waits for the held adapter TX record, which can
be the final Soup logout beat. A host cut can force link down
while the record remains held. Its generation and data stay
stable until the adapter consumes it, and a new socket cannot
open in the meantime. A transport handoff records a local
byte transfer. The order's venue disposition still comes from
a sequenced peer event.

## Receive continuity

`link_rx_*` labels each beat with its generation, offset,
bytes, and keep mask. `rx_next` counts bytes admitted to the
bridge, including bytes in its elastic receive slot. The
adapter receives one held `report_*` per accepted record. Old
records can be classified while that slot stalls, subject to
room for the reporting receipt.

| RX status | Meaning |
| --- | --- |
| 0 `ACCEPTED` | The record starts at the expected offset and is buffered for the native parser. |
| 1 `STALE` | Its generation is zero or belongs to another connection. |
| 2 `INACTIVE` | The named socket is closed or quiescing. |
| 3 `OLD_PREFIX` | The whole byte range lies behind the cursor. Older payload bytes are outside the comparison window. |
| 4 `BAD_KEEP` | The active record's byte mask is empty or noncontiguous. |
| 5 `GAP` | The active record starts beyond the next expected byte. |
| 6 `OVERLAP` | It starts behind the cursor and would introduce a new tail. |
| 7 `LIMIT` | Its end offset cannot fit the counter. |
| 8 `DUPLICATE` | Identical selected bytes and range as the last accepted record. |
| 9 `CONFLICT` | The last accepted range was repeated with different selected bytes. |

The last-record comparison ignores unselected lanes. Duplicate,
old-prefix and stale receipts add no bytes. Codes 4–7 and 9
initiate a cut before the offending bytes reach the native
parser. A preceding buffered beat can still transfer on that
edge. The close reason distinguishes host (`0`), native (`1`),
RX keep (`2`), gap (`3`), overlap (`4`), RX counter limit
(`5`), RX conflict (`6`), TX keep (`7`) and TX counter limit
(`8`). The wrapper checks adapter metadata and local byte
continuity. The TCP adapter continues to own TCP stream
reassembly and delivery.

## Checked native waveforms

![An old TCP completion is discarded while the replacement logs in and replays](transport-waveform.svg)

- **1,225 ns.** Generation 1 stages the first eight bytes of an
  Enter command. Host cut lowers the native link at **1,235 ns**
  while those bytes stay held. The adapter takes the old tagged beat
  at **1,295 ns**, and the new generation opens at **1,325 ns**.
- **2,105–2,145 ns.** Generation 2 accepts its first five login
  bytes. A delayed generation 1 tail reports `STALE` at
  **2,125 ns**. An identical repeat of the five new bytes reports
  `DUPLICATE` at **2,145 ns**. The new cursor remains at five for
  both receipts.
- **2,465–2,545 ns.** The native core enters and completes its
  replay overlap without advancing the committed cursor.
  The next live event advances it to three at **2,625 ns**. A
  byte-gap receipt cuts the adapter at **2,635 ns**. The native
  order journal keeps its one unresolved command.

![The old adapter accepts the final logout beat before close is raised](transport-logout-waveform.svg)

At **3,775 ns**, the native core has handed off its complete
Soup Logout to the wrapper and requests close. The external
adapter remains stalled until **3,810 ns**. It accepts the final
beat at **3,815 ns**, when the fence first presents the close
request. The next committed Soup sequence remains three.

## Reproduce

Run `make test-transport lint-transport synth-transport formal-transport
waveform-transport`. The standalone tape compares 10,050 cycles
across three generation and offset geometries against an independent
Python byte-range and queue model. The native fixture drives encoded
login and sequenced frames through the real parser, compares all
three serialized logins and the cut Enter prefix byte for byte, and
checks stale delivery, verified replay, cursor advancement and a
complete native logout. The 14-edge formal harness checks stable
receipts and held data, generation ordering, offset updates, flush,
and close completion interlocks. The measured VCD is
`build/transport-link.vcd`. Synthesis checks generic structure.
No device timing claim is made for the wrapper.
