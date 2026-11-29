# Passive cross-clock observation recorder

The native correlator explains completed pairs and certain failures. A
correlated report can omit a raw start, an unpaired endpoint, or evidence
that crossed after a telemetry epoch was retired. The flight recorder
attaches to the native reference-domain merge and captures individual
observations around an operation selector. It records the probe's sampled
tick and the manager's acceptance tick together.

A feed-to-order replay can trigger on the stop edge of the risk stage for
a tagged order. The host can inspect adjacent observation tags and classes
to determine whether a decoder sent a start, a risk endpoint finished, or
older evidence arrived after a flush. The two timestamps distinguish the
probe's sampled event time from receipt at the merger. Their difference
includes synchronization, FIFO and arbitration delay. It is an analysis
signal rather than a direct physical latency measurement.

```mermaid
flowchart LR
    A["Probe A · decode"] --> Q["Native async FIFOs and merge"]
    B["Probe B · risk"] --> Q
    C["Probe C · egress"] --> Q
    Q --> M["Native pair correlator"]
    Q -- "Accepted raw observation + receipt tick" --> S["Stage/tag selector and prehistory"]
    S --> R1["Window RAM A"]
    S --> R2["Window RAM B"]
    R1 --> H["Ordered trace stream"]
    R2 --> H
    S --> X["Overrun and epoch counters"]
    style A fill:#dbeafe,stroke:#2563eb,color:#172554
    style B fill:#dbeafe,stroke:#2563eb,color:#172554
    style C fill:#dbeafe,stroke:#2563eb,color:#172554
    style Q fill:#f3e8ff,stroke:#7e22ce,color:#3b0764
    style S fill:#dcfce7,stroke:#15803d,color:#14532d
    style R1 fill:#fef3c7,stroke:#d97706,color:#78350f
    style R2 fill:#fef3c7,stroke:#d97706,color:#78350f
```

## Integration

Instantiate [`multiclock_latency_telemetry_observed`](multiclock_latency_telemetry_observed.sv)
and connect `observation_reset`, `observation_valid` and `observation_data` to
[`latency_observation_capture`](latency_observation_capture.sv). Connect
`ref_clk` to `clk`, `now_tick` to the continuously incrementing raw reference
time, `event_epoch` to `active_epoch`, and `!epoch_exhausted` to `active`.
The existing [`multiclock_latency_telemetry`](multiclock_latency_telemetry.sv)
port list remains available for applications that use its original interfaces.

The observation is a one-cycle indication of an actual accepted native merge
beat, including stale epochs which the correlator discards. Recorder
capacity and sink readiness never gate that handshake. Observation sequence
numbers start at zero and count every merge acceptance after reset. A gap in
an emitted window can represent stale evidence or a boundary on the source,
and gaps between windows also include samples outside selected contexts.
The recorder does not observe events that never reached the native merge
because the source failed to obey the probe interface or reset flushed them.

The tap reports the native projection of tag, class, and probe number into
16, 8, and 8 bits. Choose geometry within those field widths for exact
identity. The native Gray sampler and CDC queues keep their original clock
and implementation constraints.

| Observation bits | Meaning |
| --- | --- |
| 127:120 | Decoded epoch attached by the local probe |
| 119:97 | Reserved zero |
| 96 | One for an end observation |
| 95:88 / 87:72 / 71:64 | Native class / tag / probe |
| 63:0 | Reference tick sampled at the local probe |

## Selector and window rules

On `cfg_valid && cfg_ready`, stage a complete configuration. Use
`cfg_enable` to enable or disable recording. Set `cfg_match` to the desired
33-bit key `{end, probe, class, tag}`. Each one in `cfg_mask` compares the
corresponding bit. For example, a mask of all ones selects one endpoint for
one tag. A mask with only class bits compares the native stage class and
ignores probe, direction and tag. A zero mask selects every observation.

`cfg_pre` is the largest retained history and `cfg_post` is the desired
number of eligible observations after the trigger. Their sum plus the
trigger must fit one bank of `2**ADDRESS_W` records. The default is 16
records per bank. If post-context is requested, set `cfg_post_ticks` to a
nonzero deadline below the half range of the 64-bit reference clock. The
timeout edge excludes any current observation on that edge. Invalid
configuration pulses `cfg_error` on the next cycle and preserves the
previous configuration. Valid commands increment the 32-bit generation.

While a capture bank is free, the recorder retains recent eligible history.
A match writes the trigger and starts post-context or freezes immediately
when the post count is zero. Trigger matches during post-context count as
ordinary post-context. The recorder resumes searching in the next bank
when the current one freezes. Frames drain in freeze order. Each held
header and record remains stable until the read transfer.

A native epoch change or deactivation closes any triggered window as an
epoch fence. A new configured generation closes it with a configuration
reason. Both discard untriggered prehistory. The closure order on a shared
edge is epoch, configuration, deadline, then normal completion. Frozen
frames keep the original epoch and generation. Both banks being frozen
causes every otherwise eligible observation to count as blocked. An
observation concurrent with the release of the oldest full bank still sees
the preceding occupancy and is counted as blocked.

## Inspecting coverage and loss

Each 64-bit lane of `counters` rolls over modulo 2^64. Lanes start with
the least-significant 64 bits. The first six disposition lanes after
`seen` partition its observation count, so the sum of those lanes equals
`seen` modulo 2^64.

| Lane | Event counted |
| --- | --- |
| 0 | All accepted native observations |
| 1 | Stored observations, including history later overwritten |
| 2 | Observations while disabled or externally inactive |
| 3 | Epoch mismatch while enabled and active |
| 4 | Eligible but both capture banks were occupied |
| 5 | Eligible but sampled on an epoch/configuration/deadline boundary |
| 6 | Nonmatch while prehistory size is zero and capture is idle |
| 7 | Blocked observations that match the current selector, a subset of lane 4 |
| 8 | Overwrites of the oldest prehistory during rolling capture, a subset of lane 1 |
| 9 | Frozen captures |

`armed` means the recorder is enabled and the telemetry instance is active.
`collecting_post` indicates an active triggered window. `frozen_windows`
exposes the two physical ownership bits for monitoring.

## Host stream format

Each framed output starts with a 320-bit header with `m_first` asserted.
It is followed by actual prehistory, trigger, and actual post-context,
in ascending observation sequence order. `m_last` marks the final observation.
A window can finish with fewer observations than requested because of
deadline, epoch or configuration boundaries. Reset clears all ownership,
counters, sequences and the config.

| Header bits | Meaning |
| --- | --- |
| 319:288 / 287:280 | Magic `0x4C4F4231` / version 1 |
| 279:272 | Closure reason, 0 complete, 1 deadline, 2 epoch, 3 configuration |
| 271:264 / 263:256 | Trigger epoch / reserved zero |
| 255:224 | Generation at trigger |
| 223:160 / 159:96 | Trigger observation sequence / reference receipt tick |
| 95:80 / 79:64 | Actual pre/post record counts |
| 63:0 | Capture identifier |

Observation words contain sequence [319:256], manager receipt tick [255:192],
the unchanged 128-bit observation [191:64], and reserved zero [63:0].
The host decoder validates boundaries, trigger position, count, epoch and
modular ordering. It emits each window as one JSON object. For example,
run `python3 observation_capture.py build/observation/native.txt` after
`make test-observation`.

## Checked waveforms

![Both recorder banks fill while the native observation merge keeps accepting records](observation-overrun-waveform.svg)

The second window freezes at 685 ns. The following three native observations
transfer while both recorder banks are frozen. The blocked count reaches
three and two of the blocked records match the trigger. The first window's
held header transfers at 895 ns.

![Native epoch change publishes a partial capture and a later deadline closes an empty post-context](observation-fence-waveform.svg)

The actual telemetry flush advances epoch at 1405 ns. An old-epoch beat
already queued by a slower probe transfers on the next rising edge.
The recorder counts it as stale and freezes one post-context record from
the original epoch. A later new-epoch trigger times out with no post-context.

`make test-observation` checks the independent Python queue model at depths
2, 4 and 16 and the real native merge at reference/probe periods of
10/6/14/22 ns and 10/26/4/18 ns. The native fixture audits the exact
observations and immutable snapshot bytes, including the actual AXI-Lite
flush. The host decoder independently verifies the emitted packet files.
`make waveform-observation` regenerates both figures from
`build/observation/native.vcd`. `make formal-observation` checks
ownership, stable backpressure and conservation of accounting on the
bounded small geometry. `make lint-observation synth-observation`
checks the portable implementation.
