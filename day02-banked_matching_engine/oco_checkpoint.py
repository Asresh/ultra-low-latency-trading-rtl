"""Preserve native order priority and verified reciprocal OCO membership."""

import argparse
from dataclasses import asdict, dataclass, replace
import json
from pathlib import Path
from struct import Struct
from zlib import crc32

from reserve_checkpoint import BadCheckpoint, Checkpoint, avoid_overwrite, extract, write_tape
from reserve_oco_model import OCO_PROFILES, PairCommand, pair_command, strict_begin
from reserve_verify import parse_trace

MAGIC = b"OCO1"
HEADER = Struct("<4sIH")
PAIR = Struct("<HH")
CRC = Struct("<I")


@dataclass(frozen=True)
class OcoCheckpoint:
    base: Checkpoint
    pairs: tuple

    def __post_init__(self):
        owners = {row.order_id: row.owner for row in self.base.orders}
        used = set()
        previous = None
        for first, second in self.pairs:
            if not (first < second and first in owners and second in owners):
                raise BadCheckpoint("invalid or absent OCO member")
            if owners[first] != owners[second] or first in used or second in used:
                raise BadCheckpoint("OCO ownership or exclusive membership disagrees")
            if previous is not None and first <= previous:
                raise BadCheckpoint("noncanonical OCO pair order")
            used.update((first, second))
            previous = first

    @classmethod
    def from_capture(cls, snapshot):
        rows = snapshot.extensions
        if len(rows) != len(snapshot.checkpoint.orders):
            raise BadCheckpoint("snapshot has no complete OCO row fields")
        claims = {}
        for row in rows:
            if row.level_visible or row.quantity or row.remaining or row.reason:
                raise BadCheckpoint("unexpected OCO snapshot padding")
            if row.refreshed:
                claims[row.maker] = row.level_total
            elif row.level_total:
                raise BadCheckpoint("unpaired row carries a companion ID")
        if any(key == sibling or claims.get(sibling) != key for key, sibling in claims.items()):
            raise BadCheckpoint("snapshot OCO membership is not reciprocal")
        return cls(snapshot.checkpoint, tuple(sorted(
            (key, sibling) for key, sibling in claims.items() if key < sibling
        )))

    def to_bytes(self):
        base = self.base.to_bytes()
        pairs = b"".join(PAIR.pack(*row) for row in self.pairs)
        body = HEADER.pack(MAGIC, len(base), len(self.pairs)) + base + pairs
        return body + CRC.pack(crc32(body))

    @classmethod
    def from_bytes(cls, raw):
        if len(raw) < HEADER.size + CRC.size:
            raise BadCheckpoint("truncated OCO checkpoint")
        magic, size, count = HEADER.unpack_from(raw)
        if magic != MAGIC or HEADER.size + size + count*PAIR.size + CRC.size != len(raw):
            raise BadCheckpoint("unknown or inconsistent OCO checkpoint")
        if CRC.unpack_from(raw, len(raw)-CRC.size)[0] != crc32(raw[:-CRC.size]):
            raise BadCheckpoint("OCO checkpoint checksum mismatch")
        rows_end = HEADER.size+size
        base = Checkpoint.from_bytes(raw[HEADER.size:rows_end])
        pairs = tuple(PAIR.iter_unpack(raw[rows_end:-CRC.size]))
        return cls(base, pairs)

    def restore(self, first_tag=0, bank=None, capture_after=False):
        geometry = self.base.geometry
        commands = list(self.base.restore(first_tag, bank, capture_after))
        commit_index = len(self.base.orders)+1
        destination = commands[0].bank
        owners = {row.order_id: row.owner for row in self.base.orders}
        tag_mask = (1 << geometry.tag_width)-1
        yield strict_begin(geometry,commands[0],len(self.pairs))
        yield from commands[1:commit_index]
        for offset, (key, peer) in enumerate(self.pairs):
            yield pair_command(geometry, key, peer, bank=destination, owner=owners[key],
                               tag=(first_tag+commit_index+offset)&tag_mask, action=PairCommand.STAGE)
        yield from (replace(cmd, tag=(cmd.tag+len(self.pairs))&tag_mask)
                    for cmd in commands[commit_index:])


def snapshots(trace, geometry):
    for capture in extract(parse_trace(trace, geometry), geometry, capture_extensions=True):
        yield capture.tag, OcoCheckpoint.from_capture(capture)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    write = commands.add_parser("capture")
    write.add_argument("trace", type=Path)
    write.add_argument("file", type=Path)
    write.add_argument("--profile", choices=OCO_PROFILES, default="default")
    write.add_argument("--bank", type=int, default=0)
    write.add_argument("--tag", type=lambda value: int(value, 0))
    read = commands.add_parser("inspect")
    read.add_argument("file", type=Path)
    restore = commands.add_parser("restore")
    restore.add_argument("file", type=Path)
    restore.add_argument("tape", type=Path)
    restore.add_argument("--bank", type=int)
    restore.add_argument("--first-tag", type=lambda value: int(value, 0), default=0)
    args = parser.parse_args()

    try:
        if args.operation == "capture":
            avoid_overwrite(args.trace, args.file)
            selected = None
            for tag, image in snapshots(args.trace, OCO_PROFILES[args.profile]):
                if image.base.bank == args.bank and (args.tag is None or args.tag == tag):
                    selected = image
            if selected is None:
                raise BadCheckpoint("no complete snapshot matches bank and tag")
            args.file.write_bytes(selected.to_bytes())
        else:
            image = OcoCheckpoint.from_bytes(args.file.read_bytes())
            if args.operation == "restore":
                avoid_overwrite(args.file, args.tape)
                write_tape(image.restore(args.first_tag,args.bank,True), image.base.geometry, args.tape)
            else:
                print(json.dumps(asdict(image),indent=2))
    except (ValueError, OSError) as error:
        parser.exit(2, f"{error}\n")


if __name__ == "__main__":
    main()
