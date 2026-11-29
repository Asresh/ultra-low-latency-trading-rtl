# Atomic admission for staged message bursts

The [burst wrapper](sliding_quota_burst.sv) stages a bounded group of
messages for one session and submits their complete cost to the
[native rolling quota guard](sliding-quota.md) once. On a pass, the
wrapper forwards the group in its original order. A denied group
sends no payload and consumes neither quota.

For example, a gateway may release a group of three synthetic test
orders together after a supervisor arms a strategy. The adapter can
stage the three normalized payloads and ask for a single charge
against both message budgets. If the remaining capacity is two,
the wrapper holds back all three and returns the first retry tick
for the group. When the guard authorizes a group, actual socket
or MAC transfers still follow the adapter's own ready/valid timing.

```mermaid
flowchart LR
    H["Group header and ordered rows"] --> S["Validate and stage payloads"]
    S --> C["Sum positive row costs"]
    C --> Q["Native port + session billing"]
    Q -->|"Pass"| O["Ordered group output"]
    Q -->|"Limit or reject"| R["Terminal receipt"]
    O --> R
    classDef src fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef budget fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef sink fill:#dcfce7,stroke:#16a34a,color:#14532d
    class H,S src
    class C,Q budget
    class O,R sink
```

The header supplies a tag, session, absolute tick, and positive
row count no greater than the configured depth. Each row repeats
the tag, contributes a positive unsigned cost, and asserts last
exactly at the declared count. An abort can close the group while
it is still being uploaded. A malformed accepted row closes the
upload immediately. Keep the producer's remaining rows local
after a terminal rejection and restart at a fresh header.

The wrapper submits the group only after the last staged row
transfers. It rejects an aggregate cost larger than the largest
native cost word before the quota ledger sees the request. Compare
the group tick to the guard's monotonic watermark and choose
row-cost units consistent with the policy. The native guard tests
the profiles active at its check edge. A later policy update can
affect future groups while a previously charged group still waits
to send, and the held terminal receipt retains the earlier
billing epoch.

Terminal statuses 0–6 are the [native admission dispositions](sliding-quota.md#admission-receipt).
The wrapper also returns the following upload outcomes.

| Status | Meaning |
| ---: | --- |
| 8 | Group count is zero or exceeds capacity. |
| 9 | A row has a foreign tag or inconsistent last marker. |
| 10 | A row has zero cost. |
| 11 | The cumulative cost would exceed the native cost encoding. |
| 12 | The caller aborted before the group reached the native guard. |

The report records transferred row count, the sum of its accepted
upload prefix, policy epoch, and any exact retry tick. Upload errors
record zero transfers and the policy epoch sampled on that edge.
A successful report follows the last payload transfer. Reset
abandons any unfinished group. Groups requiring transactional
downstream execution can use the group tag with an adapter-owned
commit and recovery policy.

![A rejected group produces no output while an admitted group retains its billed epoch](quota-burst-waveform.svg)

The first group sums to six and receives IMPOSSIBLE at 105 ns
because the private cap is five. The next group has cost four and
starts offering payload at 225 ns under epoch 2. A policy update
commits at 235 ns while its payload is held. After both payload
transfers, the terminal receipt appears at 325 ns with the captured
epoch 2. The next same-tick group is limited at 435 ns.

`make test-burst` compares 600 native group receipts and 370 exact
payload transfers across three geometries against the chronological
quota oracle. It also checks foreign tags, count failures, aborts,
arithmetic overflow, limited and impossible groups, and policy
changes during delivery. `make formal-burst` checks 15 safety edges
and reaches three witnesses. `make waveform-burst` regenerates the
trace.
