# Atomic multicast membership and cursor recovery

The [membership journal](multicast_membership_journal.sv) stages
several subscriber changes as one operation over the
[native sequenced replay buffer](replay_journal.md). It drains any
packet or gap already shown to the affected ports, programs their
cursors behind a fence, then publishes the whole new set. Other
subscribers and journal ingress stay active during the change.

## Where it fits

A feed handler can replace a recorder and move a book builder to a
new subscription boundary during an operational handover. The removed
recorder may already hold a packet. Removing it at the same edge as
the new book-builder attach could otherwise leave an incomplete old
packet or allow a new packet to escape before all members agree on
the change. The controller protects the old offer, takes one consistent
boundary for any new followers, and assigns all the changed ports a new
membership version. A third analytics consumer stays on its existing
cursor and version.

```mermaid
flowchart LR
    H["Host membership change<br/>journal epoch + expected version"] --> D["Fence selected ports<br/>drain existing offers"]
    I["Feed ingress"] --> J["Native sequenced journal"]
    J --> D
    D --> P["Program each hidden cursor"]
    P --> A["Publish membership version once"]
    A --> O["Changed subscribers"]
    J --> U["Unchanged subscribers"]
    O & U --> C["Acknowledged cursor snapshot"]
    J --> C
    C --> W["Persist with retained journal"]
    classDef host fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
    classDef ctrl fill:#fef3c7,stroke:#a16207,color:#422006
    classDef output fill:#dcfce7,stroke:#15803d,color:#14532d
    classDef storage fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    class H,I host
    class D,P,A ctrl
    class O,U output
    class J,C,W storage
```

## Control and delivery

1. A command carries `c_epoch` and `c_version`, the current journal
   epoch and global membership version. The nonempty `c_ports` mask
   names ports to change. `c_enable` and `c_follow` select enabled
   ports and live-start ports within that mask. Use a zero start for
   untouched, detached and live-start ports. An explicit replay
   start must be at or below the current journal's next sequence.
2. A valid change prevents the native reader from selecting another
   record for each named port as soon as the command transfers. A
   packet or gap already offered keeps its data, cursor and old
   membership version until accepted. Affected ports wait for those
   final handshakes. Other ports remain eligible.
3. When every affected port is idle, record the common cutover as the
   journal's pre-edge next sequence. All new followers start there.
   The controller replays that fixed value when its serial journal
   configuration commands run. A start can leave retention while
   programming proceeds. The newly published reader then gets a
   native gap showing the exact missing range.
4. The native configuration replies must match the requested port,
   operation, enabled flag and cursor. After the last good reply, one
   edge updates the global member mask and version and assigns that
   version to each changed port. The fence clears. A separate held
   control receipt echoes the command tag and changed mask, reports
   the resulting version and gives the captured cutover sequence.
   Unchanged ports retain their individual versions.
5. The controller moves each acknowledged cursor only when the port
   accepts a packet's last beat or a gap. The next cursor is the
   successor sequence or the gap's resume boundary. Combine
   `journal_epoch` and `port_versions` with the native port sequence
   when tracking delivery identity. Read a port's version alongside
   its valid packet or gap.

| Result | Meaning |
| --- | --- |
| 0 `OK` | The complete requested change is published. |
| 1 `EMPTY` | No ports were selected. |
| 2 `BAD_EPOCH` | The journal epoch changed or the request names another journal. |
| 3 `STALE_VERSION` | The expected membership version differs from the current one. |
| 4 `BAD_FIELDS` | Masks or unused starts are inconsistent. |
| 5 `FUTURE` | An explicit start exceeds the published journal boundary. |
| 6 `EXHAUSTED` | The version field cannot advance again. |
| 7 `NATIVE_FAULT` | A backend configuration receipt disagrees with the staged change. |

The controller serializes membership commands, including while a
result is held. A permanently stalled affected port keeps the change
pending. A native receipt error keeps the affected ports fenced and
sets `faulted` until reset. Unchanged output ports remain independent.
Versions never roll over within a journal run. Use a fresh journal
epoch across coordinated resets. The native journal and all interface
signals share one clock.

## Capture and restore

A `checkpoint_valid/checkpoint_ready` handshake samples the
pre-edge data for the journal epoch, version, next and earliest
sequences, enabled mask, and every port's version and acknowledged
cursor. It is accepted only outside a membership change. A packet
or gap accepted on the same edge becomes part of a later snapshot.
The result stays stable under `snapshot_ready` backpressure and does
not pause ingress or any live consumer.

For durable recovery, persist a transferred snapshot together with
an MRJ1 retained payload window from the same journal boundary.
A port's acceptance and its durable application state are separate
integration responsibilities. Drive that port's ready boundary from
the appropriate consumer commitment if the snapshot is used as its
restart checkpoint.

The [membership checkpoint tool](membership_checkpoint.py) validates
that snapshot and MRJ1 boundaries match, then seals them together as
a CRC-protected MRM1 image. The snapshot JSON carries `epoch`,
`version`, `next`, `earliest`, `members`, `versions` and `cursors`.
The last two fields are arrays in port index order.

```sh
python3 -B membership_checkpoint.py seal retained.mrj membership.json session.mrm --version-width 16
python3 -B membership_checkpoint.py restore session.mrm restore.json --epoch 8 --tag 33
```

The restore plan contains a fresh reset epoch, the earliest retained
seed, exact native ingress beats and one encoded membership request.
Republish the beats and confirm that the journal reached the saved
next value before applying that request. Members resume from their
saved cursors under the new epoch and membership version one. An
empty membership needs only the seed and journal beats. A saved
cursor behind the retained window produces a native gap rather than
skipping silently. Restoring with a new epoch lets adapters discard
outstanding old offers independently of this block.

## Checked waveforms

![A selected port drains while another subscriber continues and the new membership publishes once](docs/membership-waveform.svg)

- **82 ns.** The controller accepts the change for ports 0 and 1.
  Port 0 still holds sequence 10 in membership version 1. Port 2
  continues to accept records during the drain.
- **122 ns.** Port 0 retires its held frame, so the two named ports
  are idle. At **142 ns**, the controller publishes membership mask
  `0x6` and cutover sequence 17. Port 1's new version 2 becomes
  visible with sequence 17 at **146 ns**. Port 2 remains on version 1.

![Transferred checkpoint and retained packets restore only the requested cursor range](docs/membership-restore.svg)

A checkpoint transfers at **342 ns** with port 0 at sequence 27
and ports 1 and 2 at sequence 31. Reset starts epoch 8 at
**346 ns**, then the journal refills through next sequence 31
at **362 ns**. The restore request publishes all three members at
**394 ns**. Port 0 resumes sequence 27 at **398 ns** and drains
through 30. The other ports wait for new packets at their saved
cursor 31.

Run `make test-membership lint-membership synth-membership
formal-membership waveform-membership`. Three native configurations
compare 10,935 cycles to the independent Python set-and-journal model.
The restart fixture seals and decodes its retained window, checks the
actual snapshot transfer, and checks every restored member and cursor
against that transfer. An injected incorrect second native reply
tests the fail-closed path. Seven host tests cover boundary
mismatches, cursor consistency, corruption and empty membership.
The 15-edge formal harness checks atomic publication, held offers,
exact acknowledgment cursors and checkpoint stability. Covers reach
multi-port publication, simultaneous old hold and unrelated delivery,
a published checkpoint and stale-version rejection. The two SVGs
come from `build/membership.vcd`. Generic synthesis checks structure.
Device-specific timing and placement remain unmeasured.
