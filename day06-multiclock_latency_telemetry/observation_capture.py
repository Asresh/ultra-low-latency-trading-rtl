"""Decode and validate host traces from the Day 06 observation flight recorder."""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
from pathlib import Path
import struct


CLOSURE = ("complete", "deadline", "epoch", "configuration")
MODULO_MASK = (1 << 64) - 1


@dataclass(frozen=True)
class Observation:
    sequence: int
    receipt_tick: int
    sampled_tick: int
    epoch: int
    probe: int
    event_class: int
    tag: int
    end: bool


@dataclass(frozen=True)
class Window:
    identifier: int
    reason: str
    epoch: int
    generation: int
    trigger_sequence: int
    trigger_tick: int
    pre: int
    post: int
    observations: tuple[Observation, ...]


def decode_observation(word):
    seq, receipt = struct.unpack_from("!2Q", word)
    epoch = word[16]
    flags = int.from_bytes(word[17:20], "big")
    event_class, tag, probe, sampled = struct.unpack_from("!BHBQ", word, 20)
    if flags > 1 or any(word[32:]):
        raise ValueError("nonzero reserved observation bits")
    return Observation(seq, receipt, sampled, epoch, probe, event_class, tag, bool(flags))


def follows(previous, current):
    return 0 < ((current - previous) & MODULO_MASK) < 1 << 63


def decode_windows(lines):
    header = None
    items = []
    for line_no, line in enumerate(lines, 1):
        if not line.strip():
            continue
        try:
            first, last, payload = line.split()
            if first not in ("0", "1") or last not in ("0", "1") or len(payload) != 80:
                raise ValueError("bad trace framing or 320-bit word length")
            word = bytes.fromhex(payload)
            if first == "1":
                if header is not None or last != "0":
                    raise ValueError("interrupted trace frame or unexpected header TLAST")
                magic, version, reason, epoch, reserved, generation, seq, tick, pre, post, identity = (
                    struct.unpack("!4s4BI2Q2HQ", word)
                )
                if magic != b"LOB1" or version != 1 or reserved or reason >= len(CLOSURE):
                    raise ValueError("invalid trace header")
                if pre + post + 1 > 1024:
                    raise ValueError("trace exceeds supported hardware geometry")
                header = (identity, CLOSURE[reason], epoch, generation, seq, tick, pre, post)
                items = []
                continue
            if header is None:
                raise ValueError("observation without a header")
            observation = decode_observation(word)
            if observation.epoch != header[2]:
                raise ValueError("mixed observation epochs in one trace")
            if items and (not follows(items[-1].sequence, observation.sequence)
                          or not follows(items[-1].receipt_tick, observation.receipt_tick)):
                raise ValueError("observation order is repeated or ambiguous")
            items.append(observation)
            pre, post = header[-2:]
            final = len(items) == pre + post + 1
            if (last == "1") != final:
                raise ValueError("TLAST differs from recorded context length")
            if final:
                if (items[pre].sequence, items[pre].receipt_tick) != header[4:6]:
                    raise ValueError("trigger position or tick differs from header")
                yield Window(*header, tuple(items))
                header = None
        except ValueError as error:
            raise ValueError(f"line {line_no}: {error}") from error
    if header is not None:
        raise ValueError("truncated trace frame")


def audit_native_fixture(windows):
    expected = (
        (0, "complete", 0, 1, 2, (0, 1, 2, 3)),
        (1, "complete", 0, 1, 5, (4, 5, 6)),
        (2, "epoch", 0, 2, 10, (10, 11)),
        (3, "deadline", 1, 3, 13, (13,)),
    )
    actual = tuple(
        (w.identifier, w.reason, w.epoch, w.generation, w.trigger_sequence,
         tuple(item.sequence for item in w.observations)) for w in windows
    )
    if actual != expected:
        raise ValueError(f"native trace sequence or closure differs: {actual!r}")
    for window in windows:
        matched = window.observations[window.pre]
        if (matched.probe, matched.event_class, matched.tag, matched.end) != (1, 3, 0xA5, True):
            raise ValueError("wrong selector match at retained trigger position")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("--native-fixture", action="store_true")
    args = parser.parse_args()
    with args.capture.open(encoding="ascii") as source:
        traces = list(decode_windows(source))
    if args.native_fixture:
        audit_native_fixture(traces)
    for trace in traces:
        print(json.dumps(asdict(trace)))


if __name__ == "__main__":
    main()
