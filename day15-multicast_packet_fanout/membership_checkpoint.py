"""Seal checked membership cursors with their retained journal and plan a restore."""

import argparse
from dataclasses import asdict, dataclass
import json
from pathlib import Path
import struct
from zlib import crc32

from membership_model import Change, Profile, Snapshot, change_word
from replay_checkpoint import Archive, Reader, avoid_alias, pack_bits


HEADER = struct.Struct("<4sBI")
FOOTER = struct.Struct("<I")
MAGIC = b"MRM1"


@dataclass(frozen=True)
class RestorePlan:
    epoch: int
    seed: int
    beats: tuple
    change: object


@dataclass(frozen=True)
class MembershipArchive:
    journal: Archive
    snapshot: Snapshot
    version_width: int

    def __post_init__(self):
        s, j = self.snapshot, self.journal
        g = j.geometry
        if not 1 <= self.version_width <= 64:
            raise ValueError("membership version width must be in 1..64")
        if (s.epoch,s.next,s.earliest) != (j.epoch,j.next_sequence,j.earliest):
            raise ValueError("snapshot and retained journal boundaries disagree")
        pack_bits(s.version,self.version_width)
        pack_bits(s.members,g.ports)
        if len(s.versions) != g.ports or len(s.cursors) != g.ports:
            raise ValueError("snapshot must provide one version and cursor per port")
        for port,(version,cursor) in enumerate(zip(s.versions,s.cursors)):
            pack_bits(version,self.version_width)
            pack_bits(cursor,g.sequence_bits)
            enabled = bool(s.members & (1<<port))
            if version > s.version or (enabled and (version==0 or cursor>s.next)) or (not enabled and cursor):
                raise ValueError(f"incoherent port {port} version or cursor")

    @property
    def profile(self):
        g = self.journal.geometry
        return Profile(g.ports,g.retain,(g.max_beats,g.data_bytes,g.sequence_bits,g.epoch_bits,g.tag_bits),
                       self.version_width)

    def encode(self):
        image = self.journal.encode()
        s = self.snapshot
        data = bytearray(HEADER.pack(MAGIC,self.version_width,len(image)))
        data.extend(image)
        data.extend(pack_bits(s.version,self.version_width))
        data.extend(pack_bits(s.members,self.journal.geometry.ports))
        for version,cursor in zip(s.versions,s.cursors):
            data.extend(pack_bits(version,self.version_width))
            data.extend(pack_bits(cursor,self.journal.geometry.sequence_bits))
        data.extend(FOOTER.pack(crc32(data)))
        return bytes(data)

    @classmethod
    def decode(cls,data):
        if len(data)<HEADER.size+FOOTER.size:
            raise ValueError("truncated membership archive")
        magic,width,image_size = HEADER.unpack_from(data)
        if magic!=MAGIC or not 1<=width<=64:
            raise ValueError("invalid membership archive format")
        if crc32(data[:-FOOTER.size]) != FOOTER.unpack_from(data,len(data)-FOOTER.size)[0]:
            raise ValueError("membership archive CRC mismatch")
        read = Reader(data[HEADER.size:-FOOTER.size])
        journal = Archive.decode(read.get(image_size))
        g = journal.geometry
        version,members = read.bits(width),read.bits(g.ports)
        ports = tuple((read.bits(width),read.bits(g.sequence_bits)) for _ in range(g.ports))
        if read.offset != len(read.data):
            raise ValueError("trailing bytes in membership archive")
        snap = Snapshot(journal.epoch,version,journal.next_sequence,journal.earliest,members,
                        tuple(version for version,_ in ports),tuple(cursor for _,cursor in ports))
        return cls(journal,snap,width)

    def restore(self,epoch,tag=0):
        j,s = self.journal,self.snapshot
        pack_bits(epoch,j.geometry.epoch_bits)
        pack_bits(tag,j.geometry.tag_bits)
        if not epoch or epoch==s.epoch:
            raise ValueError("restore requires a fresh nonzero journal epoch")
        command = Change(epoch,0,s.members,s.members,0,s.cursors,tag) if s.members else None
        return RestorePlan(epoch,j.earliest,tuple(b for packet in j.packets for b in packet.beats),command)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action",required=True)
    seal = commands.add_parser("seal")
    seal.add_argument("journal",type=Path)
    seal.add_argument("snapshot",type=Path)
    seal.add_argument("output",type=Path)
    seal.add_argument("--version-width",required=True,type=int)
    restore = commands.add_parser("restore")
    restore.add_argument("archive",type=Path)
    restore.add_argument("output",type=Path)
    restore.add_argument("--epoch",required=True,type=int)
    restore.add_argument("--tag",type=int,default=0)
    args = parser.parse_args()
    try:
        if args.action=="seal":
            avoid_alias(args.output,(args.journal,args.snapshot))
            journal = Archive.decode(args.journal.read_bytes())
            snapshot = Snapshot(**json.loads(args.snapshot.read_text(encoding="utf-8")))
            archive = MembershipArchive(journal,snapshot,args.version_width)
            args.output.write_bytes(archive.encode())
        else:
            avoid_alias(args.output,(args.archive,))
            archive = MembershipArchive.decode(args.archive.read_bytes())
            plan = archive.restore(args.epoch,args.tag)
            document = asdict(plan)
            document["command_hex"] = f"{change_word(plan.change,archive.profile):x}" if plan.change else None
            document["expected_next"] = archive.journal.next_sequence
            args.output.write_text(json.dumps(document,indent=2)+"\n",encoding="utf-8")
    except (ValueError,TypeError,OSError) as exc:
        parser.exit(2,f"membership checkpoint: {exc}\n")


if __name__=="__main__":
    main()
