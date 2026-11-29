# Rational-rate timestamp replay

[`rational_stream_replayer`](rational_stream_replayer.sv) uses the original
validated event tape and native scheduler with an exact rational virtual
clock. It adds the reference tick at each offered beat and fences the run
if the reference sequence becomes discontinuous. The original
[`timestamped_stream_replayer`](timestamped_stream_replayer.sv) port list
selects the original unity-clock behavior.

A market-data verification team can replay a recording whose clock used
4 ns ticks on a device that accepts one reference sample every 6 ns.
A rate of `3/2` advances the source timeline by an average of 1.5 ticks per
device edge. This preserves the recorded cadence to the device's clock
resolution, subject to output capacity. The same tape can also run at
`3/4` to stretch the schedule and isolate queueing in a lab. Logging both
native and reference offer ticks lets the test distinguish discrete rate
quantization from observed output delay.

```mermaid
flowchart LR
    A["Timestamp tape<br/>source ticks"] --> C["Native scheduler"]
    P["Accepted START<br/>integer and fraction"] --> R["Exact phase accumulator"]
    W["Synchronous wall tick"] --> F["Continuity guard"]
    F --> R
    F -- "Fault fences scheduling" --> C
    R -- "Virtual tick" --> C
    C --> S["Held output slot<br/>data, due and offer ticks"]
    W --> S
    S --> O["Application receive handshake"]
    style A fill:#dbeafe,stroke:#2563eb,color:#172554
    style P fill:#dbeafe,stroke:#2563eb,color:#172554
    style W fill:#dbeafe,stroke:#2563eb,color:#172554
    style F fill:#fee2e2,stroke:#dc2626,color:#7f1d1d
    style R fill:#ccfbf1,stroke:#0f766e,color:#134e4a
    style C fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style S fill:#fef3c7,stroke:#d97706,color:#78350f
```

## Program and play

Load and validate native APPEND words as usual. On a START request, pass
three 16-bit unsigned fields `cfg_rate_integer`, `cfg_rate_fraction` and
`cfg_rate_denominator`. They encode the proper fraction
`integer + fraction / denominator` source ticks per advancing wall edge.
The denominator must be positive, the fractional numerator must be less
than the denominator, and the step must be positive. For example, `5/3`
uses `1, 2, 3`. An invalid rate returns `RP_BAD_RATE` (11), after native
START validation for tape state and repeat count. A successful START
pins the rate and resets the phase and virtual time.

After `e` advancing edges, virtual time and phase are determined by the
same integer division, up to saturation of the 48-bit virtual tick.

```text
p              = integer * denominator + fraction
virtual_tick   = min(0xffffffffffff, floor(e * p / denominator))
clock_phase    = (e * p) mod denominator
```

The implementation adds the proper numerator to the prior phase and
uses an extra source tick when the resulting phase reaches the
denominator. This avoids accumulated rounding across long runs and
does not require a divider in the playback path. Any wall edge that
advances the native scheduler also advances phase, including output
backpressure and a final native transfer. Pause suppresses advancement
on the accepted PAUSE edge. The accepted RESUME edge changes the pause
state and playback advances on the next edge. The phase remains
continuous through repeats. The repeat anchor is the last transfer's
virtual tick plus the native repeat gap plus one. That gap is expressed
in source ticks.

A scheduled event can occupy the slot when its due tick is at or below
the virtual tick sampled before advancement on that edge. Accelerated
rates can step past a due value. The native late counter counts any
offer whose virtual tick exceeds its due tick, including this
quantization. When several events are due, the native tape retains
insertion order and serializes them at one beat per hardware edge. The
physical transfer can occur later than `m_offered_wall` if the sink stalls.

## Reference and discontinuity

Wire `wall_tick` to a synchronous 64-bit reference sampled in the replay
clock domain. Its next value must be exactly previous plus one while
playing or paused. The reference can start at any value and wrap through
zero modulo 2^64. The accepted START edge captures `run_start_wall`,
and a new offer captures `m_offered_wall` alongside the original
`m_due`, `m_offered` and data fields. All offered fields hold until transfer.

While the run is active, a duplicate, skip or reverse step prevents a
new offer and halts the virtual clock on the first faulty edge.
`clock_fault` becomes sticky and `fault_expected` and `fault_observed`
freeze the first mismatch. A previously visible beat can transfer,
including on the detection edge. A blocked visible beat drains when
the sink accepts it, then `done` pulses. This shares the original
graceful stop behavior. A downstream packet assembler uses `done` to
discard any open partial packet. A simultaneous otherwise valid PAUSE
or RESUME returns `RP_BAD_CLOCK` (12). A normal STOP or fault drain ends
clock monitoring once the core starts waiting solely for the held beat.
An accepted new START clears the evidence and reanchors to the new
current reference tick. Reset clears the image and output as in the
native core.

The reference samples must already be synchronous and have the specified
step. Supply any clock-domain crossing or externally disciplined reference
adapter before this interface. The exact virtual scaling and discrete
edge predictions do not characterize oscillator or board-level jitter.

## Host planner and checked traces

The planner reads the existing tape formats and solves each ideal offer
edge using integer ceiling division. It includes serialization, repeats,
the native gap and modular wall wrap. It prints the START fields, predicted
wall offer/transfer and native due ticks as JSON lines. Its prediction
assumes a continuously advancing, continuously ready run without faults.
Example command for a capture-derived tape follows.

```sh
python3 replay_rate_plan.py tape.csv --rate 3/2 --start-wall 0xfffffffffffffff0 --repeats 2 --gap 8
```

![Rational replay across a paused wrap and a blocked output slot](rational-phase-waveform.svg)

The first offer advances the remainder to two for the `2/3` rate.
The pause holds that remainder while the reference crosses zero at
170 ns. Resume at 215 ns retains the fractional carry, so the next
advancing edge reaches virtual tick one. The original offered wall
stamp stays in the blocked slot until the sink transfers it at 315 ns.

![Clock discontinuity fences playback and a previously offered beat drains](rational-fence-waveform.svg)

The reference jumps from `0x63` to `0x67`. The accepted mismatch
records expected `0x64` and observed `0x67` at 1175 ns. Virtual time
holds at seven and no new beat is offered. The previously visible
beat transfers and the run retires at 1225 ns.

`make test-rational` compares the actual data, masks, event order, phase,
wall timing, control replies and counters against an independent exact
fraction model across tape depths 1, 4 and 11. The tests cover equal due
ticks, rate rejection, automatic repeats, modular reference rollover,
pause/resume, wall jumps and sink backpressure. The planner is also
checked against 50 independently simulated schedules.
`make formal-rational` proves guarded clock updates and held pins
over a 15-clock bounded tape model. `make waveform-rational`
regenerates the two figures from `build/rational/native.vcd`.
