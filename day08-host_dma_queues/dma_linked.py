"""Host contract and independent byte-range oracle for linked DMA segment plans."""
from __future__ import annotations

from dataclasses import dataclass
from enum import IntEnum
import struct

from dma_protocol import (
    Descriptor, MAX_PAYLOAD, MAX_SEGMENTS, Region, Segment, Status, VALID_FLAGS, bounded, rounded
)


NODE = struct.Struct("<QQIIII")


class LinkedOpcode(IntEnum):
    GATHER = 8
    SCATTER = 9
    DIGEST = 10


@dataclass(frozen=True)
class Link:
    following: int
    address: int
    length: int
    generation: int
    ordinal: int
    reserved: int = 0

    def encode(self):
        """Retain the exact raw format for both valid and negative fixtures."""
        return NODE.pack(self.following, self.address, self.length, self.generation,
                         self.ordinal, self.reserved)


@dataclass(frozen=True)
class Evidence:
    status: Status
    fetched: tuple[int, ...] = ()
    payload: tuple[Segment, ...] = ()


def make_descriptor(op, length, address, generation, count, **kwargs):
    """Pack the linked operation into the unchanged native SQ record size."""
    bounded(generation, 24, "chain generation")
    bounded(count, 8, "node count")
    return Descriptor(LinkedOpcode(op), length=length, address=address,
                      reserved=generation << 8 | count, **kwargs)


def plan(descriptor, aperture, read_node, *, max_segments=MAX_SEGMENTS, max_payload=MAX_PAYLOAD):
    """Preflight immutable metadata using a caller-owned exact 32-byte memory reader.

    Use None from the reader to model an AXI read-error response.
    """
    count = descriptor.reserved & 0xFF
    generation = descriptor.reserved >> 8
    if descriptor.op not in tuple(LinkedOpcode):
        return Evidence(Status.BAD_OP)
    if (descriptor.flags & ~VALID_FLAGS or (descriptor.expected_crc and not descriptor.check_crc)
            or (descriptor.verify_write and descriptor.op != LinkedOpcode.SCATTER)
            or not 1 <= count <= max_segments or generation == 0):
        return Evidence(Status.BAD_DESC)
    if (not 1 <= descriptor.length <= max_payload or descriptor.address % 8
            or descriptor.address == 0 or not aperture.contains(descriptor.address, NODE.size)):
        return Evidence(Status.ADDRESS)

    fetched, result, claimed = [], [], []
    remaining = descriptor.length
    cursor = descriptor.address
    for ordinal in range(count):
        if cursor == 0 or cursor % 8 or not aperture.contains(cursor, NODE.size):
            return Evidence(Status.CHAIN_ERROR, tuple(fetched))
        node_region = Region(cursor, cursor+NODE.size)
        if any(node_region.overlaps(item) for item in claimed):
            return Evidence(Status.CHAIN_ERROR, tuple(fetched))
        claimed.append(node_region)
        fetched.append(cursor)
        encoded = read_node(cursor)
        if encoded is None:
            return Evidence(Status.READ_ERROR, tuple(fetched))
        item = Link(*NODE.unpack(encoded))
        final = ordinal == count-1
        if (item.ordinal != ordinal or item.reserved or item.generation >> 24
                or (item.following == 0) != final):
            return Evidence(Status.CHAIN_ERROR, tuple(fetched))
        if item.generation != generation:
            return Evidence(Status.CHAIN_STALE, tuple(fetched))
        if (item.length == 0 or (not final and item.length % 8) or item.address % 8
                or item.length > remaining or not aperture.contains(item.address, rounded(item.length))):
            return Evidence(Status.SEGMENT_ERROR, tuple(fetched))
        interval = Region(item.address, item.address+rounded(item.length))
        if any(interval.overlaps(prior) for prior in claimed):
            return Evidence(Status.SEGMENT_ERROR, tuple(fetched))
        claimed.append(interval)
        remaining -= item.length
        result.append(Segment(item.address, item.length))
        cursor = item.following
    if remaining:
        return Evidence(Status.SEGMENT_ERROR, tuple(fetched))
    return Evidence(Status.OK, tuple(fetched), tuple(result))
