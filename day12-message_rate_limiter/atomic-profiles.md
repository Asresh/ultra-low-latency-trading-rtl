# Atomic live hierarchy profiles with retained debt

[`transactional_rate_limiter`](transactional_rate_limiter.sv) applies
a new port, group and session policy on the same reference edge. It
tracks outstanding debits as debt, so tightening a limit or briefly
disabling a route cannot replenish the budget. Pending policy edits
operate on an independent control channel while offers continue against
the current epoch.

For example, an exchange gateway can lower a shared port budget and
three affected session budgets at the same time during a venue limit
change. An already accepted message retains its egress ownership and
old epoch. Subsequent messages use the new hierarchy and still pay
against outstanding debt. An invalid row or a policy that would route
an enabled session through a disabled group leaves the active profile
in place. The gateway can log the rejected commit and issue a new
transaction with a corrected image.

```mermaid
flowchart LR
    C["Versioned control requests"] --> S["Staged rows"]
    S --> V["Validate topology and session migration"]
    V -->|Commit| P["Active port, groups and sessions"]
    P --> D["Refill each scope's debt under its own old rate"]
    R["Peer offers<br/>session, cost and payload"] --> D
    D --> A["One all-scope admission and debit"]
    A --> X["Held audit receipt"]
    A --> T["Held transmit payload"]
    V --> F["Control receipt and offending row"]
    style C fill:#dbeafe,stroke:#2563eb,color:#172554
    style R fill:#dbeafe,stroke:#2563eb,color:#172554
    style S fill:#fef3c7,stroke:#d97706,color:#78350f
    style V fill:#fef3c7,stroke:#d97706,color:#78350f
    style P fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style D fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style X fill:#dcfce7,stroke:#16a34a,color:#14532d
    style T fill:#dcfce7,stroke:#16a34a,color:#14532d
```

## Debt and admission

Supply a synchronous, unsigned, nondecreasing absolute `now_tick`. Equal
samples are valid. A backward sample blocks stateful admission and profile
updates on that edge and latches `time_fault`. Reset clears the fault and
all profiles and debts. Coordinate reset before counter rollover.

For an enabled row with debt `D`, anchor `a`, and rate `r`, its debt
at edge `t` is `max(0, D - (t-a)*r)`. Disabled rows retain stored debt.
An admitted offer adds its cost to the port, its group, and its session
on one edge. Each of those rows must satisfy the following inequality.

```text
projected_debt + offered_cost + applicable_floor <= capacity
```

A critical session bypasses protected floors at the port and group.
Ordinary traffic must leave both floors available. The session's own
floor is zero. A limited offer changes no stored debt.

For each row changed by a successful commit, project the debt at the
commit tick using its **previous** rate and enabled state. Keep all
remaining debt and use that tick as the new anchor. Use the new rate
from then on. Debt can exceed the new capacity after a shrink. No
positive offer passes that scope until enough debt decays. A disable
freezes the remaining debt. Re-enabling the same row retains it.
An enabled session can move to a different group only when its own
debt has decayed to zero. The old group retains its aggregate debt.

## Profile transactions

Index 0 is the port. Indices 1 through `GROUPS` refer to zero-based
groups. Indices `GROUPS+1` onward refer to zero-based sessions.
The default has two groups, four sessions, a 40-bit tick, and 16-bit
debt/cost fields. The control channel assumes a trusted configuration
producer.

Accept commands with `ctl_valid && ctl_ready` and keep offered fields
stable until transfer. Every response includes the tag and observed
epoch/token. An accepted command can replace a response transferring
on the same edge. The three configuration fields are cap, rate and
protected floor.

| Opcode | Meaning | Fields beyond tag and epoch |
| ---: | --- | --- |
| 0 | BEGIN | Token zero. Other fields zero. Success allocates the next nonzero token. |
| 1 | STAGE | Current token, row, and row profile. |
| 2 | COMMIT | Current token. Other fields zero. Atomically apply the validated staged rows. |
| 3 | ABORT | Current token. Other fields zero. Drop the staged image. |

An enabled row has positive cap, rate and floor at most cap. Only a
session may set its own group/critical bits and its group must exist.
A disabled row is encoded with zero profile fields. It preserves the
previous group if it is a session. Stage only the desired changes.
A later valid stage replaces the pending row. At commit, all enabled
sessions must route through an enabled port and enabled group.

A malformed **owned** row poisons the transaction. Its commit closes
with POISON and leaves every active row and debt untouched. A stale
command cannot poison the current owner's work. A valid owned commit
command closes on success or rejection. An owner may abort any time,
including after a clock fault. Every successful commit advances one
epoch, including an empty commit. Tokens and epochs saturate and are
never reused before reset.

| Control status | Meaning |
| ---: | --- |
| 0 | Success |
| 1 | Stale epoch, token or inactive ownership |
| 2 | Another transaction is open |
| 3 | Row index out of range |
| 4 | Malformed row or control fields |
| 5 | Staged image poisoned |
| 6 | An enabled session would depend on a disabled ancestor |
| 7 | An enabled session would change group with residual debt |
| 8 | Epoch or token cannot advance |
| 9 | Absolute time fault |

STAGE returns its row even on a row error. A topology or migration
failure returns the lowest offending session row. A structurally valid,
owned COMMIT is the only control command that fences new data admission
on its transfer edge. A rejected commit with that shape fences the
same edge and changes no active profile. Other control operations can
transfer concurrently with a peer data offer. The held control response
does not delay traffic using the currently installed policy.

## Independent audit and egress

Every accepted offer needs an audit transfer. An admitted offer also
needs one transmit transfer. Either sink can acknowledge first. The
next offer can occupy the slot when both retire. The audit carries
session, group, tag, tick, original epoch, reason, failing-scope mask
and debt snapshots before and after admission. Bit 0 of the scope mask
is the port, bit 1 is group, and bit 2 is session. The corresponding
`TOKEN_W`-bit debt lanes are in low-to-high scope order.

| Audit status | Meaning |
| ---: | --- |
| 0 | Admitted |
| 1 | One or more scopes are over their projected allowance |
| 2 | An applicable scope is disabled |
| 3 | Invalid session selector or zero cost |
| 4 | Time fault |

An admitted payload and its epoch remain stable under egress
backpressure even when a newer profile commits. The charge belongs to
the admission edge. This is the egress adapter's local budget, and an
already accepted message remains its responsibility until transmitted.

## Checked traces

![Live shrink preserves outstanding debt and a previously admitted payload](atomic-profile-debt-waveform.svg)

A peer admission brings the shared port debt to 17 at 155 ns. The
transmit sink stalls. Epoch 2 commits at 195 ns while the held
payload keeps epoch 1. The next admission still sees debt 17 and
is limited against the new port cap of six.

![Poison and topology failures roll back before coordinated disable and re-enable](atomic-profile-rollback-waveform.svg)

The malformed row poisons staging at 275 ns. The rejected commit
leaves epoch 2 active. A topology error rejects a partial disable
at 335 ns. At 395 ns a coordinated port/session disable commits.
A later reparent attempt returns status 7 because the disabled
session retains debt. A same-parent re-enable succeeds before a
later commit moves the session after its debt has decayed.

`make test-profile` compares the complete native control, audit and
transmit pins against an independent mapping-based debt oracle at two
token and generation widths. It covers all statuses, simultaneous
control/data, peer traffic, both output stall orders, and reset.
`make formal-profile` checks 13-clock bounded atomicity, debt
preservation, and all held payload paths. `make lint-profile
synth-profile` checks the native implementation.
`make waveform-profile` regenerates both figures from the RTL VCD.
