"""Compile native linked DMA fixture bytes and independent bus expectations."""
from dataclasses import dataclass, replace
from pathlib import Path
import argparse
import struct
import random

from dma_linked import Link, LinkedOpcode, make_descriptor, plan
from dma_protocol import FLAG_CRC, FLAG_VERIFY, Region, Status, crc32


SEED = 0xFFFFFFFC
SQ, CQ = 0x100, 0x300
APERTURE = Region(0x800, 0x4200)
GEN = 0xC013AC
HEAD, SECOND, THIRD = 0xFF8, 0x1800, 0x3AD0
PAY0, PAY1, PAY2 = 0x2FF8, 0x2800, 0x3628
BODY = bytes((offset * 37 + 13) % 256 for offset in range(29))
NO_ERROR = (1 << 64) - 1


@dataclass(frozen=True)
class Case:
    operation: LinkedOpcode = LinkedOpcode.GATHER
    head: int = HEAD
    generation: int = GEN
    length: int = len(BODY)
    count: int = 2
    flags: int = FLAG_CRC
    expected_crc: int = crc32(BODY)
    links: tuple = ((HEAD, Link(SECOND, PAY0, 16, GEN, 0)),
                    (SECOND, Link(0, PAY1, 13, GEN, 1)))
    media_error: int = NO_ERROR
    malformed_last: int = NO_ERROR
    completion_expected: Status = Status.OK
    hold: bool = False


def modify(case, index, **fields):
    address, node = case.links[index]
    updated = case.links[:index] + ((address, replace(node, **fields)),) + case.links[index+1:]
    return replace(case, links=updated)


def fixture_cases():
    valid = Case()
    yield replace(valid, hold=True)
    yield replace(valid, operation=LinkedOpcode.SCATTER, flags=FLAG_VERIFY|FLAG_CRC)
    three = replace(valid, count=3, links=valid.links+((THIRD, Link(0,PAY2,5,GEN,2)),))
    yield modify(three, 1, following=THIRD, length=8)
    yield replace(valid, operation=LinkedOpcode.DIGEST)
    yield replace(valid, expected_crc=0x87, completion_expected=Status.CRC_ERROR)
    yield replace(valid, head=0, completion_expected=Status.ADDRESS)
    yield replace(valid, length=0, completion_expected=Status.ADDRESS)
    yield replace(valid, count=0, completion_expected=Status.BAD_DESC)
    yield replace(valid, count=4, completion_expected=Status.BAD_DESC)
    yield replace(valid, generation=0, completion_expected=Status.BAD_DESC)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=0)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=HEAD)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=HEAD+8)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=PAY0)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=0x41F8)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 0, following=0xFFFFFFFFFFFFFFF8)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 1, following=THIRD)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 1, ordinal=0)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 1, reserved=0xAB)
    yield modify(replace(valid, completion_expected=Status.CHAIN_ERROR), 1, generation=0x11000000 | GEN)
    yield modify(replace(valid, completion_expected=Status.CHAIN_STALE), 1, generation=GEN-1)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 1, address=PAY0+8)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 1, address=HEAD)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 0, address=HEAD)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 1, address=0xFFFFFFFFFFFFFFF8)
    yield modify(replace(valid, operation=LinkedOpcode.SCATTER, completion_expected=Status.SEGMENT_ERROR),
                 1, length=0)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 0, length=9)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 1, length=12)
    yield modify(replace(valid, completion_expected=Status.SEGMENT_ERROR), 1, length=14)
    yield replace(valid, media_error=SECOND+8, completion_expected=Status.READ_ERROR)
    yield replace(valid, media_error=PAY1, completion_expected=Status.READ_ERROR)
    yield from generated_cases()
    yield replace(valid, malformed_last=HEAD, completion_expected=Status.READ_ERROR)


def generated_cases():
    rng = random.Random(8704)
    partitions = {1: (29,), 2: (8, 21), 3: (8, 8, 13)}
    for trial in range(30):
        count = rng.randint(1, 3)
        nodes = rng.sample(range(0xA00, 0xE00, 32), count)
        payloads = rng.sample(range(0x3400, 0x3A00, 32), count)
        generation = rng.randrange(1, 1 << 24)
        operation = rng.choice(tuple(LinkedOpcode))
        flags = FLAG_CRC | (FLAG_VERIFY if operation == LinkedOpcode.SCATTER else 0)
        links = tuple((node, Link(nodes[i+1] if i+1 < count else 0, payloads[i],
                                  partitions[count][i], generation, i)) for i,node in enumerate(nodes))
        case = Case(operation=operation, head=nodes[0], generation=generation, count=count,
                    flags=flags, links=links)
        if trial % 4 == 1:
            case = modify(replace(case, completion_expected=Status.CHAIN_STALE),
                          rng.randrange(count), generation=generation ^ 1)
        elif trial % 4 == 2:
            case = modify(replace(case, completion_expected=Status.CHAIN_ERROR),
                          count-1, ordinal=count)
        elif trial % 4 == 3:
            case = modify(replace(case, completion_expected=Status.SEGMENT_ERROR),
                          count-1, address=nodes[0])
        yield case


def words(address, content):
    return [(address+off, int.from_bytes(content[off:off+8],"little"))
            for off in range(0,len(content),8)]


def bursts(address, length):
    """Independent four-beat fixture bus projection, including split nodes."""
    positions = [address+8*offset for offset in range((length+7)//8)]
    while positions:
        run = [p for p in positions[:4] if p//4096 == positions[0]//4096]
        yield run[0], len(run)-1
        positions = positions[len(run):]


def compile_cases(path):
    cases = tuple(fixture_cases())
    with path.open("w",encoding="ascii") as output:
        output.write(f"{len(cases)}\n")
        for index, case in enumerate(cases):
            tag, cookie = 0x100+index, 0xABCD00000000+index
            desc = make_descriptor(case.operation,case.length,case.head,case.generation,case.count,
                                   tag=tag,cookie=cookie,flags=case.flags,expected_crc=case.expected_crc)
            nodes = {where:node.encode() for where,node in case.links}
            evidence = plan(desc, APERTURE, lambda address:
                            None if address <= case.media_error < address+32 else nodes[address],
                            max_segments=3, max_payload=64)
            submission = SQ+32*((SEED+index)&7)
            completion = CQ+32*((SEED+index)&7)
            writes = words(submission,desc.encode())
            for where, compact in nodes.items():
                writes.extend(words(where,compact))
            ar = list(bursts(submission,32))
            for where in evidence.fetched:
                if where <= case.malformed_last < where+32:
                    ar.append(next(bursts(where,32)))
                    break
                ar.extend(bursts(where,32))
            aw = []
            body = b""
            expected_memory = []
            status = evidence.status
            if status == Status.OK and case.malformed_last == NO_ERROR:
                body = BODY
                cursor = 0
                for block in evidence.payload:
                    chunk = body[cursor:cursor+block.length]
                    initial = bytes([0xA6])*block.length if case.operation == LinkedOpcode.SCATTER else chunk
                    writes.extend(words(block.address,initial.ljust((block.length+7)//8*8,b'\xa6')))
                    if case.operation == LinkedOpcode.SCATTER:
                        aw.extend(bursts(block.address,block.length))
                        expected_memory.extend(words(block.address,chunk.ljust((block.length+7)//8*8,b'\xa6')))
                    ar.extend(bursts(block.address,block.length))
                    cursor += block.length
                if any(block.address <= case.media_error < block.address+block.length
                       for block in evidence.payload):
                    status = Status.READ_ERROR
                elif case.flags & FLAG_CRC and crc32(body) != case.expected_crc:
                    status = Status.CRC_ERROR

            fatal = case.malformed_last != NO_ERROR
            if fatal:
                status = Status.READ_ERROR
            else:
                aw.extend(bursts(completion,32))
            assert status == case.completion_expected, (index,case,status)
            capture = 2 if status == Status.OK and case.operation == LinkedOpcode.SCATTER else 0
            if status == Status.OK and case.operation == LinkedOpcode.GATHER:
                capture = 1
            stream = body if capture else b""
            crc = crc32(body) if status in (Status.OK,Status.CRC_ERROR) else 0
            output.write(
                f"{index} {int(case.operation)} {int(status)} {tag:x} {cookie:x} {crc:x} "
                f"{len(body) if status == Status.OK else 0} {capture} {len(stream)} {len(writes)} "
                f"{len(ar)} {len(aw)} {len(expected_memory)} {case.media_error:x} {case.malformed_last:x} "
                f"{int(case.hold)}\n"
            )
            for group in (writes, ar, aw, expected_memory):
                for address,data in group:
                    output.write(f"{address:x} {data:x}\n")
            for _, word in words(0,stream):
                output.write(f"{word:x}\n")
    print(f"Built {len(cases)} linked native DMA records with complete AR/AW expectations")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    compile_cases(parser.parse_args().output)
