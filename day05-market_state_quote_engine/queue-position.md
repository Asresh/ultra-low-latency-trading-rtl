# Visible price-time queue attribution

A market maker can observe a posted bid at one price and still need to
know what moved that order closer to execution. The queue tracker
reports same-price displayed quantity and order counts ahead of a
generation-qualified order. It attributes decreases to trades,
cancellations or replacements and preserves a final view when the order
leaves. Use it for an internal MBO stream whose venue follows price-time
priority. Hidden quantities, allocation rules beyond visible time
priority and events outside the feed remain outside the inference.
[market_queue_position.sv](market_queue_position.sv)

```mermaid
flowchart LR
    F["Sequenced market operations"] --> N["Native book validation"]
    N --> W["Accepted feed witness"]
    W --> Q["Instrument and generation-scoped orders"]
    Q --> P["Definite and possible predecessor sets"]
    P --> A["Trade, cancel, and replace attribution"]
    P --> R["Stable diagnostic receipt"]
    A --> R
    B["Native LIVE and epoch context"] --> R
    classDef feed fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef queue fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef report fill:#fef3c7,stroke:#d97706,color:#451a03
    class F,N,W,B feed
    class Q,P,A queue
    class R report
```

## Connect to the native feed

The quote engine exposes `o_feed_commit` on a successful accepted
sequenced operation, including snapshot messages and heartbeats. It
also exposes the operation's `o_feed_epoch`, which carries the new epoch
on a snapshot begin. Wire those outputs to the tracker alongside the
original accepted market input fields. Use the engine's `o_live` and
`o_epoch` for the query context. Rejected commands and unsequenced reads
produce no witness. The tracker adds no ready signal to the native
ingress or quote stream. A missing or invalid sequence in the witness
stream fences only that tracker bank until a new snapshot begins. The
saturating `lost_witnesses` counter includes invalid bank addresses and
unusable witnessed operations.
[market_state_quote_engine.sv](market_state_quote_engine.sv)

Give each reset a fresh nonzero `run_identity`. The tracker retains
that value for the run. A usable order reference combines run,
instrument, native book epoch, numeric order ID and its nonzero
generation. Numeric IDs can be recycled. Their tracker generation
increases on every new allocation, including while rebuilding a
snapshot. It cannot wrap. A witness that would reuse an exhausted
generation fences the tracker bank. The surrounding engine continues
validating its own book. A following snapshot can reestablish tracking
for usable IDs. Reset alongside the stream to reuse exhausted IDs and
invalidate retained references.

## Priority and attribution

The tracker keeps definite and possible predecessor sets for each
same-price, same-side order. A live add joins behind all current
visible orders at its level. Partial cancel and execution reduce
quantity without changing its priority. A delete removes the remaining
displayed quantity. A replace removes the original priority and
appends its replacement after the existing orders at the new level,
including a same-price replacement. The replacement keeps the old
side and starts a new generation under the replacement ID.

When the source has an authoritative ordered snapshot, assert
`snapshot_ordered` on the snapshot begin. Same-price snapshot adds
then establish known priority in the supplied order. With an
unordered snapshot, the tracker does not infer age from snapshot row
order. Each visible peer at the same price could be ahead of a
snapshot order. A later live add is definitely behind the entire
visible snapshot cohort at that price. Bounds describe each queried
order. Actual position among uncertain orders can depend on the
same underlying priority permutation.

For each working order the reply includes both minimum and maximum
quantity and order counts ahead. The tracked decreases have separate
lower and upper cumulative quantities for executions, cancellations
including deletes, and replacements. An execution against a possible
predecessor raises the upper bound even when the definite bound stays
unchanged. The order's own executed and canceled quantities are exact.
A terminal row preserves the captured position and attribution from
its retirement edge. Its leaves become zero. The most recent retired
generation remains readable until the ID is reused or the book begins
a new snapshot.

## Query and receipt

Present the full identity with `q_valid` and wait for `q_ready`. A
zero requested generation can discover the currently retained
generation. Use the returned nonzero value for subsequent checks.
Queries sample pre-edge state and their responses hold until
`m_ready`. A later book change does not revise an offered reply.
The returned source sequence is the latest witnessed sequence at the
query edge and wraps at the native sequence width.

The response packs the fields below from high to low.

| Field | Meaning |
| --- | --- |
| Status | 0 success, 1 invalid bank or ID, 2 wrong run, 3 fenced book, 4 wrong epoch, 5 no retained row, 6 wrong generation |
| Identity and tag | Instrument, active run, book epoch, requested ID, retained generation on success, caller tag |
| Witness and order | As-of sequence, order state, side, price, leaves, own executed quantity, own canceled quantity |
| Ahead bounds | Minimum and maximum displayed quantity, then minimum and maximum order counts ahead |
| Decrease bounds | Minimum and maximum executed, then canceled, then replaced quantity ahead |

Order state 0 is working, 1 fully executed, 2 deleted, and 3 replaced.
Unavailable details are zero. Query responses are diagnostic snapshots.
If an application needs an up-to-date position, observe the book
context and query again after newer witnessed activity.

For example, a strategy can record a newly posted order behind 14
displayed shares. A later observation can show that three shares were
canceled and five were executed. That distinction helps explain
why the order moved toward the front, and it avoids treating a
withdrawal as executed market volume. The tracker keeps that account
when the original ID retires and provides a distinct generation when
the venue reuses the ID.

## Checked waveform

![A held position retains its snapshot while later cancels and trades alter the visible queue](queue-position.svg)

The unordered snapshot yields zero to eight shares ahead for order 1
at 30 ns. A new live order behind both snapshot orders reports exactly
14 shares at 42 ns. Its receipt stays held while a cancel transfers at
50 ns. At 62 ns a fresh query reports 11 shares ahead and attributes
three shares to cancellation. After the execution, the unordered
snapshot order reports an upper bound of five executed shares ahead.

Run `make queue-test` for the independent dictionary and ordinal
scoreboard across one, two, and three instruments. It checks 11,268
edges, including 5,523 responses and 4,222 held response cycles.
The native fixture connects the actual successful sequenced sideband,
exercises generation reuse after a snapshot, and verifies that a
rejected gap emits no witness and fences the query context.
`make queue-formal` checks predecessor invariants, incremental quantity
and order counts, and stable receipts through 12 bounded edges.
Use `make queue-waveform` to regenerate the trace. Generic synthesis
checks structure. The relative order sets grow with the number of
order slots and need timing and resource measurements on a target device.
