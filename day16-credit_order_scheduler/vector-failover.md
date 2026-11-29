# Epoch-fenced vector lease failover

`vector_lease_failover.sv` routes booked orders from the
[vector-credit scheduler](vector-scheduler.md) to multiple transport
adapters. A lane switch can move orders that the stage has never
offered. Orders already offered to an adapter keep their path, identity
and position in the logical lane. The native ledger retains descriptor
and byte ownership throughout.

## Where it fits

An FPGA order gateway can feed a primary and standby transmit adapter
from one budgeting stage. During a planned link drain, host control can
park one logical session lane and later move its staged orders to the
replacement adapter. Separate lanes can continue to transmit. If the
old adapter has a held offer, it must complete that handshake before
later orders from its logical lane can enter the replacement path.
This keeps order within the lane and avoids sending a second copy of an
operation with an uncertain transport outcome. If the old adapter
cannot resolve its held interface, that lane waits for external
reconciliation and a coordinated restart.

Apply the [causal order gate](causal-gate.md) upstream for venue
dependencies. An adapter's accepted transfer and return describe
local transport resources. A venue acknowledgment goes to the causal
gate on its own channel.

```mermaid
flowchart LR
    C["Venue ordering gate"] --> Q["Vector credit scheduler"]
    Q -- "Booked slot, run, generation" --> F["Per-lane staged FIFO"]
    H["Host route command<br/>expected run and epoch"] --> F
    F --> P["Adapter 0<br/>independent hold"]
    F --> S["Adapter 1<br/>independent hold"]
    P & S --> R["Check sent path and epoch"]
    R -- "Cumulative return" --> Q
    Q -- "Authoritative delta or close" --> R
    classDef order fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef credit fill:#fef3c7,stroke:#d97706,color:#422006
    classDef adapter fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef control fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    class C,F order
    class Q,R credit
    class P,S adapter
    class H control
```

## Route and ownership rules

1. A native `g_*` grant stages a booking by slot and appends it to the
   FIFO for its logical credit lane. The grant already owns its
   descriptor and byte vector. The failover stage stores the original
   run, generation, resource request, tag and payload in that slot.
2. A route command names the logical lane, active run and expected
   current lane epoch. An accepted change increments the epoch and
   either selects a physical path or parks the lane. The command
   takes effect on that edge for heads that have never stalled on an
   adapter. A held offer keeps its captured epoch and path. A newer
   command has to name the epoch reported by the preceding change.
3. Each physical path selects one ready-to-route FIFO head by rotating
   among its logical lanes. A path can transfer a head on every edge
   if its sink is ready. If a visible offer stalls, that path locks
   its complete payload and the source lane keeps the head. Multiple
   adapters can accept orders simultaneously from different lanes.
4. An accepted physical transfer pops the head and records which path
   and epoch sent that slot. That slot cannot be offered again. The
   matching ledger lease remains charged until the ledger confirms
   release of both resource dimensions. A later route change leaves
   sent provenance intact so that the old adapter can finish draining.
5. A completion must match a published slot's run, generation,
   physical path and offer epoch. The return interface accepts a
   completion for a new physical transfer starting on the following
   cycle. The failover stage forwards matching requests to the ledger.
   The ledger controls whether the cumulative update advances, repeats,
   regresses, exceeds the booking or retires it. Only an exact
   successful native close releases the failover slot for reuse.

A lane can park while its FIFO contains booked work. This retains the
original reservations. Configure enough shared vector capacity for other
lanes to progress during a drain. The adapter's ready pin controls its
own local admission capacity.

## Interfaces

The interfaces use rising-edge ready/valid handshakes. A producer
keeps payload stable while stalled. Packed vector fields place path
or lane zero in the least significant slice. Size `PATHS` for active
physical adapters and `SLOTS` to match the upstream ledger.

| Channel | Signals and contract |
| --- | --- |
| Native booking | Connect scheduler `g_*` to failover `g_*`. The scheduler provides successful bookings with a nonzero generation. The failover stage accepts each lease slot once, then waits for confirmed close before reusing it. |
| Route control | `c_valid/c_ready`, `c_lane/c_run/c_expected_epoch/c_enable/c_path`. Use a valid adapter when enabling a lane, or path zero when parking. The `cfg_*` reply carries resulting path, enable state and epoch. |
| Physical adapter heads | Packed `m_valid/m_ready` and `m_slots/m_lanes/m_runs/m_generations/m_epochs/m_descriptors/m_bytes/m_tags/m_payloads`. The path index is part of the transmitted identity. |
| Physical completions | `r_valid/r_ready` carries path, epoch, native identity, dimension mask, totals and request tag. Stamp the physical path at the adapter's return ingress and echo its transmitted epoch. |
| Ledger completion link | Connect failover `nr_*` to scheduler `r_*` and scheduler `a_*` to failover `na_*`. One forwarded return is outstanding. The failover `a_*` receipt adds the physical path and epoch to the resulting deltas and close flag. |
| Observability | `queued_counts` includes held heads. `route_epochs/route_paths/route_enabled` expose current route state. `occupied_slots` covers staged and published orders, `published_slots` covers transferred orders, and `held_paths` shows locked ports. |

Control distinguishes applied changes (`0`), bad route encoding (`1`),
stale run or epoch (`2`), exhausted epoch (`3`) and unchanged route
(`4`). Epochs start at one and never wrap. Set a sufficiently wide
`EPOCH_W` for the intended switch policy. The stage and native
scheduler share the same reset and new nonzero `run_identity`.
Restart only with external adapter and venue state fenced.

The return path preserves the ledger's `0–5` statuses. The stage
reports `BAD_RETURN` (`1`) for an invalid path, slot or zero epoch,
`STALE_RETURN` (`2`) for an untransferred or stale lease, and
`WRONG_ROUTE` (`6`) for a published lease with mismatched provenance.
An incoherent ledger receipt reports `NATIVE_MISMATCH` (`7`) and keeps
the stage's reservation fenced. A stalled receipt holds its fields.

## Checked waveform

![Old-path transfer, migrated order and fenced returns](vector-failover-waveform.svg)

- **22 ns.** Path 0 offers tag `0x51` in epoch 1 while the adapter
  is stalled. A second order queues in the same lane. Path 1 can
  independently transfer lane 1's tag `0x61` at **34 ns**.
- **42 ns.** The lane changes to epoch 2 and path 1. The stalled
  offer keeps its old path and epoch. An early return reports
  `STALE_RETURN` at **54 ns** while the ledger still owns 17 bytes.
- **70 ns.** Path 0 accepts tag `0x51` with epoch 1. Tag `0x52`
  becomes visible on path 1 with epoch 2 and transfers at **74 ns**.
- **78 ns.** A return that presents tag `0x51`'s lease on the
  replacement path reports `WRONG_ROUTE`. The original adapter's
  cumulative releases apply at **94 ns** and **106 ns**. Only its
  final successful report closes the slot, and the remaining
  nine owned bytes belong to the other two orders.

Run `make test-failover lint-failover synth-failover formal-failover
waveform-failover` from Day 16. The test benches instantiate the same
vector scheduler and ledger as the production path. Their independent
Python model uses queues and maps for the staged and sent state and
compares route state, all adapter beats, return receipts and native
ownership over 10,545 cycles in three geometries. The benches also
check that each slot's transmitted generations strictly increase within
a run. The 12-edge formal harness checks ownership conservation, head
ordering, held adapter, command and receipt stability, and provenance
before forwarding. Covers reach concurrent adapter sends, migration
during a hold, an old-epoch send, wrong-route rejection and a close.

`make waveform-failover` regenerates the SVG from
`build/vector-failover.vcd`. Synthesis checks generic logic structure.
Device-level clock and implementation resources require mapping and
place-and-route.
