"""Reconcile per-bank journals against true binary DMA ring and packet captures."""

import argparse
from dataclasses import dataclass
from pathlib import Path
from struct import pack, unpack_from
from tempfile import TemporaryDirectory
from uuid import UUID
from zlib import crc32

from dma_audit import PacketCapture, assemble_stream
from dma_queue_journal import JournalStore, QueueIdentity, Snapshot


STAGES = ("initial", "blocked", "write_hold", "retired", "released")
READBACK, PULL, PUSH, FENCE = 4, 1, 2, 3
ORDINAL_MASK = (1 << 64) - 1


def payload(salt, length):
    return bytes((73 * salt + 29 * offset + 3 * offset * offset) % 256 for offset in range(length))


@dataclass(frozen=True)
class Command:
    op: int
    tag: int
    cookie: int
    offset: int = 0
    length: int = 0
    salt: int = 0
    flags: int = 0

    @property
    def data(self):
        return payload(self.salt, self.length)

    def submission(self, bank):
        address = 0x800 + bank * 0x2000 + self.offset if self.length else 0
        return pack("<IHBBQQII", self.length, self.tag, self.flags, self.op, address, self.cookie, 0, 0)

    def result_prefix(self, bank):
        return pack("<IHBBQ3xBI", self.length, self.tag, self.op, 0, self.cookie, bank, crc32(self.data))


def workloads(banks):
    """Independently describe the three roles and idle extra banks in the simulator."""
    commands = [
        (Command(PUSH, 0x0100, 0x08000001, 0x7F8, 13, 6, 4),
         Command(FENCE, 0x0101, 0x08000002),
         Command(FENCE, 0x0102, 0x08000003)),
    ] + [()] * (banks - 2)
    if banks > 2:
        commands[1] = (Command(PULL, 0x0200, 0x08010001, 0x7F8, 25, 9),)
    commands.append(
        (Command(READBACK, 0x0300, 0x08FF0001, 0x8D0, 17, 4),
         Command(FENCE, 0x0301, 0x08FF0002),
         Command(PULL, 0x0302, 0x08FF0003, 0x950, 11, 7),
         Command(READBACK, 0x0303, 0x08FF0004, 0x8D0, 17, 4)),
    )
    return commands


def identity(bank, depth):
    generation = UUID(int=0x8FEE_29E4_73BC_4C13_A916_7621_7D7C_2600 + bank)
    return QueueIdentity(generation, bank, (0xFFFFFFFD + bank) & 0xFFFFFFFF,
                         depth, 0x100 + bank * 0x2000, 0x300 + bank * 0x2000)


def read_snapshots(directory, banks):
    records = {}
    for row in (directory / "cursors.txt").read_text(encoding="ascii").splitlines():
        stage, bank, depth, *fields = row.split()
        bank = int(bank)
        key = (stage, bank)
        if key in records:
            raise AssertionError(f"duplicate capture {key}")
        name = directory / f"{stage}-{bank}"
        snap = Snapshot(
            identity(bank, int(depth)), *(int(field, 16) for field in fields[:4]),
            name.with_suffix(".sq.bin").read_bytes(), name.with_suffix(".cq.bin").read_bytes(),
            int(fields[4]),
        )
        records[key] = Snapshot.decode(snap.encode())
    if tuple(records) != tuple((stage, bank) for stage in STAGES for bank in range(banks)):
        raise AssertionError("capture omits or reorders a stage or bank")
    return records


def expected_progress(stage, bank, total, role):
    """Return posted, committed and released row counts at a controlled probe."""
    if stage in ("retired", "released"):
        return total, total, total if stage == "released" else 0
    if not total or stage == "initial":
        return 0, 0, 0
    if stage == "blocked":
        if role == "bulk":
            return 2, 2, 0
        return (2 if bank == 0 else 1), 0, 0
    return total, total - (role != "pull"), 0


def compare_capture(directory, banks):
    snapshots = read_snapshots(directory, banks)
    expected_commands = workloads(banks)
    expected_packets = [
        PacketCapture(bank, command.tag, command.cookie, command.data)
        for bank, commands in enumerate(expected_commands)
        for command in commands
        if command.op == PULL
    ]
    with (directory / "packets.txt").open(encoding="ascii") as stream:
        if list(assemble_stream(stream)) != expected_packets:
            raise AssertionError("packet-lock arbitration changed the payload, order or sideband")

    with TemporaryDirectory(prefix="banked-journey-", dir=directory) as temporary:
        scratch = Path(temporary)
        for bank, commands in enumerate(expected_commands):
            role = "bulk" if bank == banks - 1 else "capture" if bank == 0 else "pull"
            store = JournalStore(scratch / f"dma-{bank}.journal")
            configuration = snapshots["initial", bank].identity
            store.create(configuration)
            store.prepare(0, (command.submission(bank) for command in commands))
            for stage in STAGES:
                expected_state = expected_progress(stage, bank, len(commands), role)
                posted, retired, released = expected_state
                restart = JournalStore(store.path)
                plan = restart.reconcile(snapshots[stage, bank])
                actual = restart.read()
                if (actual.published, len(actual.completions), actual.released) != expected_state:
                    raise AssertionError(f"unexpected journal state at {stage} for bank {bank}")
                archive_before = expected_progress(STAGES[STAGES.index(stage)-1], bank, len(commands), role)[1] \
                    if stage != "initial" else 0
                if (plan.completed_begin, plan.completed_end) != (archive_before, retired):
                    raise AssertionError("resume did not archive just the new committed prefix")
                expected_writes = [
                    (ordinal, configuration.sq.address(configuration.pointer(ordinal)), commands[ordinal].submission(bank))
                    for ordinal in range(posted, min(len(commands), retired + configuration.depth))
                ]
                if [(write.ordinal, write.address, write.record) for write in plan.writes] != expected_writes:
                    raise AssertionError("resume plan could replay an already published SQ position or change its bytes")
                if plan.release_head != configuration.pointer(retired):
                    raise AssertionError("journal attempted to release speculative completion bytes")
                if stage == "released" and (released != len(commands) or plan.has_doorbell):
                    raise AssertionError("fully released bank has residual doorbell work")
                previous_tick = None
                for index, raw in enumerate(actual.completions):
                    if raw[:24] != commands[index].result_prefix(bank):
                        raise AssertionError(f"exact CQ mismatch for bank {bank}, ordinal {index}")
                    tick = unpack_from("<Q", raw, 24)[0]
                    if previous_tick is not None and not 0 < ((tick - previous_tick) & ORDINAL_MASK) < 1 << 63:
                        raise AssertionError("bank timestamp failed to advance in order")
                    previous_tick = tick
            if commands and configuration.pointer(len(commands)) < configuration.seed:
                print(f"bank {bank} independently reopened across 32-bit rollover")
    total_bytes = sum(len(packet.payload) for packet in expected_packets)
    print(f"PASS banked DMA binary audit: {banks * len(STAGES)} snapshots, "
          f"{sum(map(len, expected_commands))} exact CQ identities, {total_bytes} packet bytes")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--banks", type=int, required=True)
    args = parser.parse_args()
    compare_capture(args.directory, args.banks)
