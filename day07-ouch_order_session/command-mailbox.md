# Multi-producer OUCH command mailbox

[ouch_command_mailbox.sv](ouch_command_mailbox.sv) connects several independent
application engines to one [native OUCH session](ouch_order_session.sv). A
desk can run a market-making strategy and a liquidation strategy on separate
producer ports while using one exchange account. They can reuse the same
local tag values and accept command results at different rates. A supervisor
assigns native order slots to producers and can transfer a slot after
its working order and outstanding request settle.

```mermaid
flowchart LR
    Strategy0["Market maker"] --> FIFO0["Producer 0 FIFO"]
    Strategy1["Liquidation engine"] --> FIFO1["Producer 1 FIFO"]
    Admin["Slot supervisor"] --> Lease["Slot owner and generation"]
    Lease --> FIFO0
    Lease --> FIFO1
    FIFO0 --> Dispatch["Round-robin native scheduler"]
    FIFO1 --> Dispatch
    Lease --> Dispatch
    Dispatch -->|"One held command"| Native["Native OUCH session"]
    Native -->|"High-water and slot query"| Lease
    Native -->|"Typed notices"| Correlate["Native command correlator"]
    Correlate --> Receipt0["Producer 0 receipt"]
    Correlate --> Receipt1["Producer 1 receipt"]
    Correlate --> Audit["Complete native notice stream"]
    Native -->|"SoupBinTCP"| Peer["Venue adapter"]
    classDef app fill:#cffafe,stroke:#0891b2,color:#164e63
    classDef control fill:#ede9fe,stroke:#7c3aed,color:#2e1065
    classDef core fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef notice fill:#dcfce7,stroke:#16a34a,color:#052e16
    class Strategy0,Strategy1,FIFO0,FIFO1 app
    class Admin,Lease control
    class Dispatch,Native,Peer core
    class Correlate,Receipt0,Receipt1,Audit notice
```

## Slot ownership

Every slot starts disabled at generation zero. The trusted supervisor offers
the slot, proposed owner, enable bit, and expected generation on
`c_valid/c_ready`. The mailbox reads the corresponding native
`query_view.live` and `query_view.pending` using `native_query_slot`.
A change requires no live order or pending native request, no previously
authorized queued command for the slot, and no held or outstanding mailbox
command for it. The successful edge increments the generation, gates
producer intake for that slot, and publishes the new lease in a held
`ctl_valid/ctl_ready` receipt. Set the owner field to zero when disabling
a slot.

| Control code | Meaning |
| --- | --- |
| 0 | Lease updated. The receipt returns the new owner, enabled state, and generation. |
| 1 | Slot address or requested owner is out of range. |
| 2 | Expected generation differs from the current generation. |
| 3 | The native query shows a live order or pending request. |
| 4 | The requested ownership already matches the current lease. |
| 5 | An authorized FIFO item or in-flight command still uses the slot. |
| 6 | Generation is exhausted. The counter stays at its maximum. |
| 7 | A notice correlation fault has fenced commands and ownership changes. |

For example, a strategy can cancel its order, wait for the venue
acknowledgment to clear both native busy indicators, then release its
slot. A stale buffered command carries its older generation and receives a
local failure even if the slot later returns to the same producer.
Reset clears the mailbox queues, leases, and reports. Coordinate reset with
native recovery and upstream producers, and reassign leases from trusted
state before resuming. Keep the mailbox powered across ordinary TCP reconnects.

## Producer and native handshakes

All channels share the same clock. Producer zero uses the least significant
slice in `s_commands`, `s_generations`, and `results`. Each FIFO has
`DEPTH` entries and accepts at most one offer per producer per clock.
An enqueue records the current lease verdict. The scheduler rechecks a
valid lease before dispatch, retains FIFO order per producer, and rotates
among nonempty producers whose previous receipt can retire. A blocked
producer receipt can hold that producer's FIFO head while the other
producers continue. The scheduler holds the native command through a
ready/valid stall and waits for its native `N_COMMAND` notice before taking
its next command. The notice must echo the held command's slot and tag.
It must also echo the issued command's reference for Enter, Replace, Cancel, or
Retry. Query returns the stored reference from the order table.

Connect `native_cmd_*` to the session's **sole** command ingress.
Connect `highest_order_ref` and the slot query directly to that session.
The mailbox issues `highest_order_ref + 1` for Enter and Replace. The
producer supplies zero in their `order_ref` field. Replace still supplies the
current `previous_order_ref`. Cancel carries the live reference and Retry
carries the pending command's exact reference. A native validation failure
may leave the reference high-water mark unchanged, in which case the next
allocation can use the same candidate. Once native accepts an Enter or
Replace, its existing reference fence and journal track that allocation.
Any checkpoint import or alternative command producer needs separate
coordination before connecting to this interface.

The result slice packs `{mailbox code[2:0], tag[15:0], slot[7:0],
generation[GENERATION_W-1:0], order_ref[31:0], native_status[7:0]}`.
On code 0, the native status reports the outcome of **local** admission.
The venue's acknowledgment, reject, or fill arrives independently in
the notice stream.

| Result code | Meaning |
| --- | --- |
| 0 | Correlated native result. Order reference and status come from its notice. |
| 1 | Unsupported command or malformed mailbox reference fields. |
| 2 | Native slot address is out of range. |
| 3 | Slot is disabled or belongs to another producer. |
| 4 | Producer generation differs from the slot lease. |
| 5 | The native 32-bit reference high-water mark is exhausted. |
| 6 | The native command stream could not be correlated. The receipt retains the held command's reference for diagnosis. |

The independent `notice_valid/notice_ready` port copies every native
notice unchanged and in order, including local command results, replay
notices, and venue events. Its one-entry buffer backpressures the native
notice stream when full. A missing sink service can therefore halt native
progress. An unsolicited or mismatched `N_COMMAND` sets sticky
`faulted`, preserves the raw notice for audit, and stops new producer
intake and lease mutations. A native command already held on the pins
keeps its ready/valid contract. Use the retained native state and captured
notices to reconcile ownership before coordinated reset.

## Checked native waveforms

![Two producers share the native command interface while TCP TX and one receipt are stalled.](command-mailbox-waveform.svg)

The fixture accepts both producer offers at 1,175 ns. Reference 1 enters the
native table at 1,195 ns, and its producer receipt becomes valid at 1,205 ns.
Reference 2 is held from 1,215 ns until the native serializer can accept it
at 1,335 ns. Producer 1 consumes its receipt at 1,355 ns while producer 0
still has its receipt held. Both requests carry local tag `0x55`.

![A native fill frees the slot before reassignment and rejects the old generation.](command-mailbox-lease-waveform.svg)

The venue fill commits at 2,555 ns. The supervisor transfers slot 0 at
2,565 ns, changing its generation from 1 to 2. A producer request using
generation 1 receives a local stale result at 2,595 ns. The corrected
request offers native reference 4 at 2,635 ns and enters the native table
at 2,645 ns.

```sh
make test-command-mailbox lint-command-mailbox synth-command-mailbox
make formal-command-mailbox mailbox-waveform
```

The Python queue model and pin scoreboard compare 10,095 clocks across
three geometries. They exercise full-queue replacement, receipt and audit
stalls, stale generations, terminal identifiers, native validation failures,
and correlation faults. The native fixture independently generates exact
SoupBinTCP frame bytes and all native notices for two enters, a replace,
a closing fill, and a new enter after reassignment. The bounded formal
check explores 13 steps on a two-producer, two-slot instance. It checks
queue and lease invariants, output stability, exact raw notice delivery,
and native result ownership. Its covers exercise a lease commit, matching
and mismatching native results, and dispatch while a different producer's
receipt is held. Generic synthesis checks structure at the default geometry.
