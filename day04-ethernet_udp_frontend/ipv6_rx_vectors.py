"""Byte-level IPv6 RX oracle and reproducible MAC fixture generator."""

import argparse
from dataclasses import dataclass, replace
from ipaddress import IPv6Address
from pathlib import Path
import random
import struct


OK, STREAM, MAC, CAP, ETYPE, VLAN, L2 = range(7)
IP_SHAPE, IP_LENGTH, FRAGMENT = 7, 8, 9
PROTOCOL, UDP_LENGTH, CHECKSUM, ZERO = 11, 12, 13, 14
EXT_LENGTH, EXT_ORDER, EXT_LIMIT, OPTION_ACTION, NO_NEXT, JUMBO = range(48, 54)
SRC = IPv6Address("2001:db8:12ab:34cd:9876:5432:abcd:efd1").packed
DST = IPv6Address("ff3e:40:2001:db8::beef:7").packed
MAC_HEADER = bytes.fromhex("3333beef0007024751aa4321")
VLAN_TYPES = (0x8100, 0x88A8)
MAX_FRAME, MAX_EXTENSION = 512, 64


@dataclass(frozen=True)
class Frame:
    wire: bytes
    bad_beat: int = -1
    first_fault: int = -1
    keep_fault: int = -1


def checksum(content):
    if len(content) & 1:
        content += b"\0"
    result = sum(word for (word,) in struct.iter_unpack("!H", content))
    while result > 0xFFFF:
        result = (result >> 16) + (result & 0xFFFF)
    return result ^ 0xFFFF


def udp_segment(payload, ports=(18000, 19000), src=SRC, dst=DST):
    raw = struct.pack("!4H", *ports, len(payload) + 8, 0) + payload
    udp_checksum = checksum(src + dst + struct.pack("!I3xB", len(raw), 17) + raw) or 0xFFFF
    return raw[:6] + struct.pack("!H", udp_checksum) + payload


def extension(following, options=b"\0" * 6):
    length = len(options) + 2
    if length % 8:
        raise ValueError("extension must occupy a multiple of eight bytes")
    return bytes((following, length // 8 - 1)) + options


def frame(next_header, content, tags=(), src=SRC, dst=DST, hop=23, ethertype=0x86DD):
    l2 = MAC_HEADER + b"".join(struct.pack("!HH", *tag) for tag in tags)
    ip = struct.pack("!IHBB16s16s", 0x6AE71A10, len(content), next_header, hop, src, dst)
    return Frame((l2 + struct.pack("!H", ethertype) + ip + content).ljust(60, b"\0"))


def amended(packet, index, replacement):
    return replace(packet, wire=packet.wire[:index] + replacement + packet.wire[index + len(replacement):])


def oracle(packet):
    """Read a byte-array as an L2 datagram; return status, metadata and UDP body."""
    wire = packet.wire
    size = len(wire)
    if packet.keep_fault >= 0 or packet.first_fault >= 0:
        return STREAM, b"", b""
    if packet.bad_beat >= 0:
        return MAC, b"", b""
    if size > MAX_FRAME:
        return CAP, b"", b""
    if size < 14:
        return L2, b"", b""
    pos = 12
    tpid = int.from_bytes(wire[pos:pos + 2], "big")
    tags = []
    while tpid in VLAN_TYPES:
        if len(tags) == 2:
            return VLAN, b"", b""
        if pos + 6 > size:
            return L2, b"", b""
        tci, tpid = struct.unpack_from("!HH", wire, pos + 2)
        tags.append(tci)
        pos += 4
    if tpid != 0x86DD:
        return ETYPE, b"", b""
    pos += 2
    if size < pos + 40:
        return IP_LENGTH, b"", b""
    control, ip_size, initial, hop, src, dst = struct.unpack_from("!IHBB16s16s", wire, pos)
    if control >> 28 != 6:
        return IP_SHAPE, b"", b""
    content_pos = pos + 40
    end = content_pos + ip_size
    if not end <= size <= max(60, end):
        return IP_LENGTH, b"", b""

    kind = initial
    pos = content_pos
    seen_destination = False
    while kind in (0, 60):
        if kind == 0 and ip_size == 0:
            return JUMBO, b"", b""
        if (kind == 0 and pos != content_pos) or (kind == 60 and seen_destination):
            return EXT_ORDER, b"", b""
        if end - pos < 8:
            return EXT_LENGTH, b"", b""
        following, units = wire[pos:pos + 2]
        limit = pos + (units + 1) * 8
        if limit > end:
            return EXT_LENGTH, b"", b""
        if limit - content_pos > MAX_EXTENSION:
            return EXT_LIMIT, b"", b""
        seen_destination |= kind == 60
        option = pos + 2
        while option < limit:
            option_type = wire[option]
            if option_type == 0:
                option += 1
                continue
            if option + 1 >= limit:
                return EXT_LENGTH, b"", b""
            option += 2 + wire[option + 1]
            if option > limit:
                return EXT_LENGTH, b"", b""
            if option_type & 0xC0:
                return OPTION_ACTION, b"", b""
        pos, kind = limit, following

    if kind == 44:
        return FRAGMENT, b"", b""
    if kind == 59:
        return NO_NEXT, b"", b""
    if kind != 17:
        return PROTOCOL, b"", b""
    if end - pos < 8:
        return UDP_LENGTH, b"", b""
    sport, dport, udp_size, check = struct.unpack_from("!4H", wire, pos)
    if udp_size != end - pos:
        return UDP_LENGTH, b"", b""
    if not check:
        return ZERO, b"", b""
    transport = wire[pos:end]
    if checksum(src + dst + struct.pack("!I3xB", len(transport), 17) + transport):
        return CHECKSUM, b"", b""

    body = transport[8:]
    outer, inner = (tags + [0, 0])[:2]
    meta = struct.pack(
        "!4BI8x12s16s16s10H", 0, initial, kind, hop, control, wire[:12], src, dst,
        sport, dport, len(body), size, outer, inner, ip_size, pos - content_pos, check, len(tags),
    )
    return OK, meta, body


def directed():
    qinq = ((0x88A8, 0xB321), (0x8100, 0x6123))
    priority = ((0x8100, 0xA000),)
    direct = frame(17, udp_segment(bytes(range(25))))
    opts = extension(60, b"\x21\x02ab\0\0") + extension(17, b"\x01\x04\0\0\0\0")
    with_opts = frame(0, opts + udp_segment(bytes(range(31, 50))), qinq)
    bad_checksum = amended(with_opts, len(with_opts.wire)-1, b"\xaf")
    yield direct, OK
    yield with_opts, OK
    yield bad_checksum, CHECKSUM
    yield frame(17, udp_segment(b""), priority, hop=0), OK
    yield frame(17, udp_segment(b"\x92"), qinq), OK
    yield frame(17, udp_segment(bytes(MAX_FRAME-62))), OK
    yield replace(direct, bad_beat=0), MAC
    yield replace(direct, bad_beat=3), MAC
    yield replace(direct, keep_fault=0), STREAM
    yield replace(direct, first_fault=0), STREAM
    yield replace(direct, first_fault=2), STREAM
    yield replace(direct, keep_fault=(len(direct.wire)-1)//8), STREAM
    yield Frame(direct.wire[:12]), L2
    yield Frame(direct.wire + bytes(MAX_FRAME)), CAP
    yield Frame(MAC_HEADER + bytes.fromhex("810012348100")), L2
    yield frame(17, udp_segment(b"a"), tags=qinq + priority), VLAN
    yield frame(17, udp_segment(b"a"), ethertype=0x0800), ETYPE
    yield amended(direct, 14, b"\x4a"), IP_SHAPE
    yield amended(direct, 18, b"\xff\xff"), IP_LENGTH
    yield replace(direct, wire=direct.wire[:-1]), IP_LENGTH
    yield replace(direct, wire=direct.wire + b"\x00"), IP_LENGTH
    yield amended(direct, 30, b"\xcf"), CHECKSUM
    yield amended(direct, 48, b"\x9c"), CHECKSUM
    yield amended(direct, 54, b"\x00"), CHECKSUM
    yield amended(direct, 58, b"\x00\x00"), UDP_LENGTH
    yield amended(direct, 60, b"\x00\x00"), ZERO
    for nh in (6, 43, 50, 51, 58, 135, 253):
        yield frame(nh, bytes(14)), PROTOCOL
    yield frame(44, extension(17) + udp_segment(b"atomic-fragment")), FRAGMENT
    yield frame(59, b""), NO_NEXT
    yield frame(0, b""), JUMBO
    yield frame(0, b"\x11\x00"), EXT_LENGTH
    yield frame(0, b"\x11\xff" + bytes(6)), EXT_LENGTH
    yield frame(60, extension(17, bytes(70)) + udp_segment(b"large option")), EXT_LIMIT
    yield frame(0, extension(17, bytes(62)) + udp_segment(b"exact option limit")), OK
    yield frame(60, extension(0) + extension(17) + udp_segment(b"late hop")), EXT_ORDER
    yield frame(60, extension(60) + extension(17) + udp_segment(b"repeat dest")), EXT_ORDER
    yield frame(60, extension(17, b"\x20\xfa" + bytes(4)) + udp_segment(b"bad size")), EXT_LENGTH
    yield frame(60, extension(17, bytes(5) + b"\x01")), EXT_LENGTH
    for kind in (0x40, 0x80, 0xC2):
        yield frame(60, extension(17, bytes((kind, 0, 0, 0, 0, 0))) + udp_segment(b"ignored")), OPTION_ACTION
    yield frame(0, extension(17)), UDP_LENGTH
    yield frame(60, extension(59)), NO_NEXT
    empty = udp_segment(b"\0\0")
    adjusted = checksum(SRC + DST + struct.pack("!I3xB", len(empty), 17)
                        + empty[:6] + bytes(4))
    negative_zero = udp_segment(struct.pack("!H", adjusted))
    assert negative_zero[6:8] == b"\xff\xff"
    yield frame(17, negative_zero), OK


def generated(seed, count):
    rng = random.Random(seed)
    for _ in range(count):
        tags = tuple((rng.choice(VLAN_TYPES), rng.randrange(1 << 16)) for _ in range(rng.randrange(3)))
        src = rng.randbytes(16)
        dst = rng.randbytes(16)
        ports = tuple(rng.randrange(1 << 16) for _ in range(2))
        payload = rng.randbytes(rng.randrange(381))
        udp = udp_segment(payload, ports, src, dst)
        nh = rng.choice((0, 17, 60))
        content = udp if nh == 17 else extension(17, bytes(8 * rng.randrange(8) + 6)) + udp
        packet = frame(nh, content, tags, src, dst, rng.randrange(256))
        chance = rng.randrange(10)
        if chance == 0:
            index = rng.randrange(14 + 4 * len(tags), len(packet.wire))
            packet = amended(packet, index, bytes((packet.wire[index] ^ 1,)))
        elif chance == 1:
            packet = replace(packet, wire=packet.wire[:rng.randrange(1, len(packet.wire))])
        elif chance == 2:
            packet = replace(packet, bad_beat=rng.randrange((len(packet.wire)+7)//8))
        yield packet


def data_word(data):
    return int.from_bytes(data, "little")


def write_tape(path, packets):
    histogram = {}
    with path.open("w", encoding="ascii") as output:
        output.write(f"{len(packets)}\n")
        for packet in packets:
            status, meta, payload = oracle(packet)
            histogram[status] = histogram.get(status, 0) + 1
            beats = (len(packet.wire)+7)//8
            output.write(f"{beats} {status} {meta.hex() or '0'} {len(payload)}\n")
            for beat in range(beats):
                data = packet.wire[beat*8:beat*8+8]
                keep = 0x55 if beat == packet.keep_fault else (1 << len(data))-1
                flags = ((beat == packet.bad_beat) << 2) | (((beat == 0) ^ (beat == packet.first_fault)) << 1)
                flags |= beat == beats-1
                output.write(f"{flags:x} {keep:02x} {data_word(data):016x}\n")
            for offset in range(0, len(payload), 8):
                output.write(f"{data_word(payload[offset:offset+8]):016x}\n")
    return histogram


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, default=4622)
    parser.add_argument("--count", type=int, default=220)
    args = parser.parse_args()
    packets = []
    for packet, reason in directed():
        actual = oracle(packet)[0]
        if actual != reason:
            raise AssertionError(f"Directed packet expected {reason}, oracle got {actual}: {packet.wire.hex()}")
        packets.append(packet)
    packets.extend(generated(args.seed, args.count))
    counts = write_tape(args.output, packets)
    print(f"IPv6 UDP oracle generated {len(packets)} frames with status totals {dict(sorted(counts.items()))}")


if __name__ == "__main__":
    main()
