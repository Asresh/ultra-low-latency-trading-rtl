# Deferred admissions under a rolling quota

`rolling_quota_scheduler` connects per-session FIFOs and audit/TX mailboxes to the
[exact rolling-window guard](sliding-quota.md). Every native attempt uses the current
absolute tick. A limited head remains queued with the native retry hint. A change
to the active configuration epoch makes that head eligible for reevaluation, even
before its previous hint. A peer spending shared capacity in the meantime can
move the actual next-feasible tick, so every retry checks both budgets again.

```mermaid
flowchart LR
    In["Ingress<br/>session, cost, payload, lifetime"] --> F["Ordered FIFO per session"]
    F --> A["Round-robin eligible heads"]
    Tick["Absolute tick"] --> A
    C["Epoch-checked profile"] --> G["Exact rolling quota guard"]
    A -->|"Eligible"| G
    G -->|"Limited · park until tick or new epoch"| F
    G -->|"Terminal result"| H["Terminal slot per session"]
    A -->|"Expired or clock fault"| H
    H --> R["Independent audit ready/valid"]
    H --> O["Independent TX ready/valid on admission"]
    classDef queue fill:#ddecff,stroke:#3265a1,color:#0b2545
    classDef policy fill:#fff1c6,stroke:#a46817,color:#492d10
    classDef output fill:#d2f4e6,stroke:#206e50,color:#103a28
    class F,A queue
    class C,G,Tick policy
    class H,R,O output
```

## Channel contracts

The ingress port accepts one offer on `s_valid && s_ready`. It snapshots
`s_session`, nonzero `s_cost`, 16-bit `s_tag`, opaque `s_data`, and the
`[s_earliest, s_expiry)` lifetime. Past earliest ticks are allowed. Unknown
sessions, zero cost, empty lifetimes, already-expired offers and offers during
a sticky clock fault handshake with `s_rejected` and receive no queue slot or
deferred audit. A well-formed offer to a full FIFO waits. A terminal head pop
allows a same-edge replacement at full depth.

The guard chooses one shared or private profile row through the existing
`cfg_*` interface. The master passes its last known `cfg_expected_epoch`.
The guard handles validation, reports the native disposition, and preserves
recorded costs across successful changes. A simultaneous eligible native
probe waits for the configuration transfer. The following probe uses the new
epoch. Local expiry and clock-fault receipts can publish on the same edge as
configuration, with the pre-edge epoch.

Each session exposes `queued`, `retry_pending`, `retry_known`, and
`retry_tick`. These describe the saved head hint. `retry_pending` can stay
high while a revised probe is in flight. An unrepresentable retry remains
parked until expiry or a successful configuration change. The arbiter skips
a parked head unless its hint is due, the epoch changed, its lifetime ended or
the clock faulted. Younger entries in the same session remain ordered.
Ready peers may continue through the round-robin guard pipeline.

One independently backpressured terminal slot per session holds the audit and
any admitted TX payload. Each half delivers once. Tag, epoch and decision tick
are shared across the two halves for correlation. The scheduler waits until
both offered halves have transferred before using the slot for the next
message. The terminal outputs use independent ready masks and session-indexed
packed buses. No ready sink mask participates in native debit arithmetic.

| Audit code | Disposition |
| ---: | --- |
| 0 | Admitted by the guard, with a TX word |
| 1 | Lifetime expired before a successful admission |
| 2 | Shared or private profile disabled |
| 3 | Cost exceeds the shared or private profile cap |
| 4 | Clock regressed or native time check failed |
| 5 | Unexpected native request rejection |

`audit_attempts` counts accepted guard probes for that head and saturates at
255. Usage and blocked-scope fields copy the native receipt on native
decisions. A local expiry or clock-fault record carries the observed tick,
prior attempt count, and zero usage and blocked fields. A fault tick can be
below an earlier audit tick.

`now_tick` is a synchronous unsigned absolute time. Equal samples and jumps
forward are valid. A backward sample suppresses fresh guard probes that cycle
and latches a clock fault. The scheduler drains queued heads as clock-fault
audits when their session slots free. An already accepted native probe can
still deliver its decision at the original tick. Reset clears queued offers,
mailboxes, time and native quota configuration/history. The host should use its
reset generation to reconcile halves it consumed before the reset and program
the profile again before accepting traffic.

An admission uses the native probe edge as its economic timestamp. An already
admitted frame can wait for its TX sink past its ingress expiry. Where a
venue's limits depend on the physical transmit edge, use the
[scheduled quota ledger](quota-calendar.md) and claim on that edge.

## Gateway example

An order gateway can queue short-lived amendments separately by strategy
session against a venue's shared rolling message cap. A strategy whose
private cap is full waits until its oldest charged message rolls out. The
scheduler can still admit another strategy without moving or copying the
first strategy's queue. An operations update to the shared cap takes effect
through the epoch-checked guard and wakes parked heads for immediate
reevaluation. Expired amendments produce an audit receipt and no TX word.
The integrator supplies the actual venue windows, policy, authorized session
mapping and reset generation.

## Simulation captures

Both images are generated by the Icarus pin test using the real guard.
The time ruler shows simulation nanoseconds. Signal values are hexadecimal,
including the absolute quota ticks.

![Exact rolling retry and peer TX isolation](rolling-deferred-epoch-waveform.svg)

Session 0 first parks tag 2 until tick 18 (`0x12`). Session 1 spends eight
shared credits at tick 17, so session 0's native retry changes to tick 21
(`0x15`). The shared-cap update publishes epoch 5 at tick 19 (`0x13`).
Session 0 passes its third attempt immediately under the new profile while
session 1's TX remains held. Later, tag 4 expires at tick 23 before its saved
retry at tick 27.

![Exclusive expiry after an out-of-range retry](rolling-deferred-expiry-waveform.svg)

At tick 251 (`0xFB`), the guard reports limited. The computed retry is 258 and
cannot fit the eight-bit fixture clock. The queue head remains parked with no
finite hint and retires when the clock reaches its exclusive expiry at 255
(`0xFF`). The audit publishes status 1 without a new native probe.

## Verification

```sh
make test-rolling-deferred lint-rolling-deferred
make formal-rolling-deferred synth-rolling-deferred waveform-rolling-deferred
```

The regression compares 8,957 cycles against an independent Python oracle
across the one-session/depth-one and three-session/depth-three configurations.
The oracle keeps unbounded accepted-event history and enumerates future ticks
to find the first feasible retry. It also tracks FIFO order, two independent
sink handshakes per session, profile status and exact occupancy. Directed
cases include full-slot replacement on the expiry edge, a stalled peer,
clock regression before issue, a prior probe that completes across a later
rollback, and out-of-range retry arithmetic.

The 14-cycle reduced-geometry SAT proof checks FIFO bounds, transaction
identity, probe lifetime, full-slot replacement legality and stable pinned
outputs. Generic synthesis checks the default design. The single native
guard serializes probes, taking three clocks per probe with downstream
capacity. Queue storage grows with session count, FIFO depth and payload
width. The RTL simulation and synthesis figures describe the checked design
with no board timing claims.
