# Certified retry authorization

`ouch_certified_session` adds an explicit recovery control plane to the native OUCH session engine. A retry requires a complete host manifest that names the current socket, pinned session, committed next Soup sequence, and exact pending command. The native order engine continues to own the order ledger, peer packet ordering, serializer, and order admission rules.

An order gateway can lose a TCP connection after queuing a replace or cancel and before seeing its outcome. In a recovery workflow, the gateway first catches up on sequenced responses, then reconciles remaining pending references against the venue or a separately trusted order custody record. It can approve one retransmission for each eligible slot on the new socket. A socket cut alone leaves the delivery outcome ambiguous. A replay catch-up event supplies the next committed sequence and still leaves the external disposition to the reconciliation system.

```mermaid
flowchart LR
    A["Persisted native pending state"] --> H["Host reconciliation"]
    V["Trusted venue or custody evidence"] --> H
    H --> S["Stage exact approved rows"]
    R["Current socket, session<br/>and committed next sequence"] --> S
    S --> C["Publish the complete manifest"]
    C --> G["Check again at native Retry enqueue"]
    R --> G
    T["Current native pending word"] --> G
    G --> X["Original OUCH bytes"]
    G --> K["Held native decision"]
    X --> P["Spend that slot for this socket"]
    classDef host fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef native fill:#ede9fe,stroke:#7c3aed,color:#32165d
    classDef commit fill:#dcfce7,stroke:#16a34a,color:#14532d
    class A,V,H host
    class R,T,G,X native
    class S,C,K,P commit
```

## Recovery channel

Management requests and receipts use separate ready/valid channels on the native clock. Commands continue through the regular order port while management is staged. The current retry receives priority on the shared native inspection port, so a simultaneous ROW waits. The receipt echoes operation, manifest ID and request slot. Its count reflects the staged rows after the operation.

| Operation | Required fields | Effect |
| --- | --- | --- |
| BEGIN | ID, socket epoch, pinned session, committed next sequence, row count | Open a staging page for one current caught-up connection. The ID must exceed the last published ID. |
| ROW | Open ID, slot and complete native pending command | Check the full pending word and stage that slot once. A cancel's native word contains the canonical previous reference. |
| COMMIT | Open ID | Recheck the context and exact row count, then publish all entries together. A zero-row manifest denies every retry. |
| ABORT | Open ID | Discard the staged page, leaving any published page alone. |

The status values are success (0), changed or inactive context (1), invalid staging state (2), invalid or nonmonotonic ID (3), an invalid slot or pending word (4), a duplicate slot (5), and invalid row count (6). A manifest can become stale immediately if a peer event commits on the same edge as the management transaction. The receipt confirms that transaction. `manifest_live` shows whether the published set still matches the current context.

The epoch starts at 1 on the first sampled socket rise and increments on later rises. With the default 32-bit epoch, the core fences new manifests once the counter would wrap. A sampled link drop clears the open and published pages and all spent slots. The published ID high-water mark stays until FPGA reset. Authoritative control and application storage must be associated with the current hardware boot so a later boot uses fresh operator evidence.

## Retry decision and wire boundary

The native engine checks session activity and replay state first. It then checks the published permission on the same edge on which the local command can enter the serializer. It re-evaluates the socket epoch, session, committed next sequence, and full pending command whenever an offered retry is blocked. Every sequenced event advances the committed next sequence and invalidates the previous certificate. Independent native checks still enforce the slot, exact order reference, market state and kill latch.

Status 32 means the slot has no published permission. Status 33 means its certificate or pending command is stale. Status 34 means the slot has already queued a retry on this socket. Each is a native `N_COMMAND` notice and consumes no Soup sequence. A successful enqueue sets the slot's spent bit even if its output is later cut before transmission. Installing another manifest on the same socket preserves that bit. A fresh socket requires fresh evidence and permits a new decision. If an eligible retry and a replacement manifest commit on the same edge, the retry uses the previous manifest and spends the same socket-scoped bit.

`retry_enqueued` identifies the local logical enqueue. TCP handoff comes later, after the final accepted beat, and a venue disposition comes on a separate protocol path. The manifest never fabricates an order acknowledgement or updates delivered exposure.

## Host evidence

The [host compiler](ouch_recovery_manifest.py) accepts an OCP1 image from a trusted checkpoint or reconciled shadow ledger and an external evidence document. It verifies the image, its ID and SHA-256 digest, the exact ten-byte pinned session, and committed next sequence. Each pending slot requires one matching disposition with a source reference and hash of its complete pending command word. The `approved` disposition becomes a ROW. The `observed` and `unresolved` dispositions stay in the host decision record without granting a permission. Evidence origin and authority belong to the application. The SHA-256 values bind exact bytes, and the FPGA independently compares the actual pending word.

```sh
make test-manifest
python3 -B ouch_recovery_manifest.py build/manifest-8/reconciled.ocp
python3 -B ouch_recovery_manifest.py build/manifest-8/reconciled.ocp \
    --evidence build/manifest-8/evidence.json
```

The checked fixture builds its OCP1 image from an independent native lifecycle oracle after replay, then routes the generated packed manifest through the actual RTL control channel. The CLI's `requests_hex` contains the packed `manifest_request_t` values in offer order. The driver verifies all returned operations, IDs, slots, and row counts before treating the transfer as a successful publication.

## Checked native waveform

![A venue event invalidates the manifest while a second retry waits on the native serializer](retry-manifest-waveform.svg)

The first manifest publishes at 6,195 ns. The permitted retry for slot 0 enqueues at 6,515 ns while the TCP sink waits, and the spent mask records that enqueue. A retry for the pending cancel starts waiting at 6,530 ns. The peer system event commits at 6,715 ns and advances the next sequence from 3 to 4. The blocked request then receives status `0x21` at 6,755 ns with no duplicate transmission. A new manifest publishes at 7,205 ns, and a slot 0 retry receives status `0x22` because the local socket has already spent its permission.

`make test-manifest` exercises two-, five- and eight-slot native geometries against independent manifest and order models. Across the three profiles it checks 54 control replies, 24 exact wire frames, 63 native notices, and 63 state barriers. Eleven host unit tests cover missing, conflicting, corrupted and mis-scoped evidence and incorrect receipts. `make formal-manifest` checks held result stability, atomic publication, spent-slot enforcement, disconnect cleanup and fail-closed epoch saturation over 14 clocks with two slots and a two-bit epoch. Generic synthesis of the default certified top reports 123,069 cells. `make waveform-manifest` regenerates the checked SVG from the native fixture.
