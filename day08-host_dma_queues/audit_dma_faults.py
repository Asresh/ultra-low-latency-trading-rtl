"""Decode DMA fault evidence and independently verify the native fault fixture."""

from argparse import ArgumentParser
from dataclasses import asdict, dataclass
from pathlib import Path
import json


KINDS = ("read_response", "read_last", "read_unowned", "write_response", "write_premature")


@dataclass(frozen=True)
class Witness:
    kind: str
    context_known: bool
    owner: int
    address: int
    progress: int
    burst_beats: int
    expected_last: bool
    observed_last: bool
    response: int
    sq_head: int
    sq_tail: int
    cq_head: int
    cq_tail: int
    tick: int

    @classmethod
    def decode(cls, payload, bank_width):
        widths = (3, 1, bank_width, 64, 9, 9, 1, 1, 2, 32, 32, 32, 32, 64)
        if payload < 0 or payload >= 1 << sum(widths):
            raise ValueError("fault payload exceeds the configured record geometry")
        fields = []
        for width in reversed(widths):
            fields.append(payload & ((1 << width) - 1))
            payload >>= width
        kind, context, owner, address, progress, burst, expected, observed, response, *cursors = reversed(fields)
        if kind >= len(KINDS):
            raise ValueError(f"unknown fault kind {kind}")
        if not context and any((owner, address, progress, burst, *cursors[:-1])):
            raise ValueError("context-free fault has noncanonical context")
        return cls(KINDS[kind], bool(context), owner, address, progress, burst,
                   bool(expected), bool(observed), response, *cursors)


@dataclass(frozen=True)
class Record:
    run: int
    fabric: bool
    write: bool
    bank: int
    sequence: int
    witness: Witness


def records(path, banks):
    if not 1 <= banks <= 256:
        raise ValueError("bank count outside native range")
    bank_width = max(1, (banks - 1).bit_length())
    unique = {}
    for line, text in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
        try:
            run, fabric, write, bank, sequence, payload = (int(field, 16) for field in text.split())
            if not (0 < run < 1 << 32 and fabric in (0, 1) and write in (0, 1)
                    and 0 < sequence and (bank == 0 if fabric else 0 <= bank < banks)):
                raise ValueError("invalid journal envelope")
            witness = Witness.decode(payload, bank_width)
            if witness.context_known and witness.owner >= banks:
                raise ValueError("fault context has an out-of-range owner")
            if not fabric and (not witness.context_known or witness.owner != bank):
                raise ValueError("owned fault differs from its journal bank")
            if bool(write) != witness.kind.startswith("write") or bool(fabric) != (
                witness.kind in ("read_unowned", "write_premature")
            ):
                raise ValueError("fault reason differs from its scope")
            key = (run, bool(fabric), bool(write), bank, sequence)
            entry = Record(*key, witness)
            if unique.setdefault(key, entry) != entry:
                raise ValueError("conflicting reuse of one journal sequence")
        except ValueError as exc:
            raise ValueError(f"{path}:{line}: {exc}") from exc
    return list(unique.values())


def check_fixture(report, trace_path):
    ticks = {}
    for raw in trace_path.read_text(encoding="ascii").splitlines():
        run, reason, tick = (int(field, 16) for field in raw.split())
        key = run, KINDS[reason]
        if key in ticks:
            raise ValueError(f"fixture observed a repeated native fault {key}")
        ticks[key] = tick
    q0, q1 = 0xfffffffd, 0xfffffffe
    sq1 = 0x2100 + (q1 % 8) * 32
    cq0 = 0x300 + (q0 % 8) * 32
    first = (q0, q0 + 1, q0, q0)
    second = (q1, q1 + 1, q1, q1)
    cases = (
        (0x31, False, False, 1, "read_response", True, 1, sq1, 0, 4, False, False, 2, second),
        (0x31, False, True, 0, "write_response", True, 0, cq0, 4, 4, False, False, 2, first),
        (0x32, False, False, 1, "read_last", True, 1, sq1, 0, 4, False, True, 0, second),
        (0x33, True, False, 0, "read_unowned", False, 0, 0, 0, 0, False, True, 3, (0, 0, 0, 0)),
        (0x33, True, True, 0, "write_premature", True, 0, cq0, 0, 4, False, False, 0, first),
    )
    expected = []
    for run, fabric, write, bank, kind, context, owner, address, progress, beats, exp, seen, resp, cursors in cases:
        tick = ticks.pop((run, kind))
        expected.append(Record(run, fabric, write, bank, 1,
            Witness(kind, context, owner, address, progress, beats, exp, seen, resp, *cursors, tick)))
    if ticks or expected != report:
        raise ValueError(f"native evidence mismatch\nactual {report!r}\nexpected {expected!r}")


if __name__ == "__main__":
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("capture", type=Path)
    cli.add_argument("--banks", type=int, required=True)
    cli.add_argument("--verify-native-trace", type=Path)
    args = cli.parse_args()
    captured = records(args.capture, args.banks)
    if args.verify_native_trace:
        check_fixture(captured, args.verify_native_trace)
    print(json.dumps([asdict(record) for record in captured], indent=2))
