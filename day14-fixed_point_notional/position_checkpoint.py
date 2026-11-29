"""Capture a successful hardware SEAL and compile its exact restore state."""

from argparse import ArgumentParser
from dataclasses import asdict, dataclass
import json
from pathlib import Path
from tempfile import NamedTemporaryFile
from zlib import crc32

from position_basis_model import Basis, GEOMETRIES, Geometry, RESTORE, SEAL

SCHEMA = "position-basis-1"
PROFILES = {**GEOMETRIES, "production": Geometry(4, 32, 32, 32, 68, 16, 32, 16, 1)}


def peel(packed, *widths):
    if not 0 <= packed < 1 << sum(widths):
        raise ValueError("packed record exceeds its declared field width")
    fields = []
    for width in reversed(widths):
        fields.append(packed & ((1 << width)-1))
        packed >>= width
    return tuple(reversed(fields))


def signed(bits, width):
    return bits - (1 << width) if bits >= 1 << (width-1) else bits


def canonical(payload):
    return json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("ascii")


def geometry(fields):
    g = Geometry(**fields)
    if any(type(value) is not int for value in asdict(g).values()):
        raise ValueError("geometry fields must be integers")
    if not (1 <= g.books <= 256 and 1 <= g.qty <= g.pos <= 128 and 2 <= g.pnl <= 256 and
            1 <= g.price <= 128 and 1 <= g.epoch <= 64 and 1 <= g.seq <= 64 and
            1 <= g.tag <= 64 and 0 <= g.fraction <= 31 and g.bridge in (0, 1)):
        raise ValueError("invalid position ledger geometry")
    return g


def basis_from_word(g, packed):
    short, held, cost, qty, anchor, rem, gain, fees = peel(
        packed, 1, g.pos, g.basis, g.pos, g.basis, g.pos, g.pnl, g.pnl)
    result = Basis(bool(short), held, cost, qty, anchor, rem, signed(gain, g.pnl), signed(fees, g.pnl))
    if not result.valid(g):
        raise ValueError("position checkpoint violates the exact allocation or P&L invariant")
    return result


@dataclass(frozen=True)
class Checkpoint:
    geometry: Geometry
    book: int
    epoch: int
    sequence: int
    exhausted: bool
    seal_tag: int
    basis: Basis

    def payload(self):
        return {"schema": SCHEMA, "geometry": asdict(self.geometry), "book": self.book,
                "epoch": self.epoch, "sequence": self.sequence, "exhausted": self.exhausted,
                "seal_tag": self.seal_tag, "state": hex(self.basis.wire(self.geometry))}

    @classmethod
    def from_payload(cls, data):
        fields = {"schema", "geometry", "book", "epoch", "sequence", "exhausted", "seal_tag", "state"}
        if set(data) != fields or data["schema"] != SCHEMA:
            raise ValueError("unknown position checkpoint schema")
        g = geometry(data["geometry"])
        book, epoch, sequence, tag = (data[name] for name in ("book", "epoch", "sequence", "seal_tag"))
        exhausted = data["exhausted"]
        if (any(type(x) is not int for x in (book, epoch, sequence, tag)) or type(exhausted) is not bool or
            not 0 <= book < g.books or not 0 < epoch < 1 << g.epoch or
            not 0 <= sequence <= g.max_seq or not 0 <= tag < 1 << g.tag or
            (exhausted and sequence != g.max_seq)):
            raise ValueError("invalid sealed position identity")
        packed = int(data["state"], 16)
        if data["state"] != hex(packed):
            raise ValueError("packed checkpoint must use canonical hexadecimal")
        return cls(g, book, epoch, sequence, exhausted, tag, basis_from_word(g, packed))

    @classmethod
    def from_reply(cls, g, packed):
        op, native, status, book, epoch, seq, tag, active, exhausted, state, released, opened, \
            delta, unrealized, net = parse_reply(g, packed)
        if op != SEAL or native or status or active or any((released, opened, delta, unrealized)):
            raise ValueError("capture requires a successful native SEAL reply")
        seed = basis_from_word(g, state)
        if signed(net, g.pnl) != seed.net:
            raise ValueError("sealed reply net P&L does not match the packed state")
        item = cls(g, book, epoch, seq, bool(exhausted), tag, seed)
        return cls.from_payload(item.payload())

    def restore(self, epoch, sequence, tag):
        g = self.geometry
        if not self.epoch < epoch < 1 << g.epoch:
            raise ValueError("restore epoch must increase within the checkpoint epoch width")
        if not 0 <= sequence <= g.max_seq or not 0 <= tag < 1 << g.tag:
            raise ValueError("restore cursor or tag exceeds the checkpoint width")
        fields = {"s_op": RESTORE, "s_book": self.book, "s_epoch": epoch, "s_sequence": sequence,
                  "s_tag": tag, "s_seed": hex(self.basis.wire(g)), "s_price": 0, "s_quantity": 0,
                  "s_sell": False}
        fees = {"s_fee_bps": 0, "s_round": 0, "s_limit_en": False, "s_limit": 0} if g.bridge else {
            "s_fee": 0, "s_native_status": 0,
        }
        return fields | fees


def parse_reply(g, packed):
    return peel(packed, 3, 3, 4, g.key, g.epoch, g.seq, g.tag, 1, 1, g.state,
                g.basis, g.basis, g.basis+1, g.basis+1, g.pnl)


def save(path, checkpoint):
    payload = checkpoint.payload()
    record = {"payload": payload, "crc32": f"{crc32(canonical(payload)):08x}"}
    temporary = None
    try:
        with NamedTemporaryFile("w", encoding="ascii", dir=path.parent, delete=False) as file:
            temporary = Path(file.name)
            file.write(canonical(record).decode("ascii")+"\n")
        temporary.replace(path)
    finally:
        if temporary is not None and temporary.exists():
            temporary.unlink()


def read(path):
    envelope = json.loads(path.read_text(encoding="ascii"))
    if set(envelope) != {"payload", "crc32"}:
        raise ValueError("invalid checkpoint file envelope")
    data = envelope["payload"]
    if envelope["crc32"] != f"{crc32(canonical(data)):08x}":
        raise ValueError("position checkpoint checksum mismatch")
    return Checkpoint.from_payload(data)


def capture(profile, source):
    g = PROFILES[profile]
    sealed = []
    for line in source.read_text(encoding="ascii").splitlines():
        packed = int(line, 16)
        op, _, status, *_ = parse_reply(g, packed)
        if op == SEAL and status == 0:
            sealed.append(Checkpoint.from_reply(g, packed))
    if not sealed:
        raise ValueError("capture contains no successful SEAL")
    return sealed, sealed[-1]


def main():
    parser = ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("capture")
    export.add_argument("source", type=Path)
    export.add_argument("output", type=Path)
    export.add_argument("--profile", choices=PROFILES, default="production")
    check = commands.add_parser("inspect")
    check.add_argument("input", type=Path)
    resume = commands.add_parser("restore")
    resume.add_argument("input", type=Path)
    resume.add_argument("--epoch", type=int, required=True)
    resume.add_argument("--sequence", type=int, required=True)
    resume.add_argument("--tag", type=int, required=True)
    args = parser.parse_args()
    try:
        if args.command == "capture":
            sealed, selected = capture(args.profile, args.source)
            save(args.output, selected)
            if read(args.output) != selected:
                raise ValueError("checkpoint readback disagrees with its capture")
            print(f"PASS {len(sealed)} sealed hardware states; saved book {selected.book}, epoch {selected.epoch}")
        elif args.command == "inspect":
            selected = read(args.input)
            print(json.dumps({**selected.payload(), "decoded": asdict(selected.basis)}, indent=2))
        else:
            print(json.dumps(read(args.input).restore(args.epoch, args.sequence, args.tag), indent=2))
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(2, f"{error}\n")


if __name__ == "__main__":
    main()
