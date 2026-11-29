"""Independent wire-FCS and edited-output scoreboards."""

from argparse import ArgumentParser
from pathlib import Path
from random import Random
from zlib import crc32

from splice_vectors import input_words, lane_word, rows_to

OK, FRAMING, LENGTH, TOO_LONG, BAD_EDIT, BAD_PATCH, BAD_FCS = range(7)


def reflect(value, width):
    return int(f"{value:0{width}b}"[::-1], 2)


def crc32c(data):
    """Use an MSB-first Castagnoli reference and reverse at the boundaries."""
    state = 0xffffffff
    for byte in data:
        state ^= reflect(byte, 8) << 24
        for _ in range(8):
            high = state & 0x80000000
            state = (state << 1) & 0xffffffff
            if high:
                state ^= 0x1edc6f41
    return reflect(state, 32) ^ 0xffffffff


def trailer(data, castagnoli):
    return (crc32c(data) if castagnoli else crc32(data)).to_bytes(4, "little")


def scoreboard(desc, words, width, capacity, prefix_limit):
    tag, wire_size, head, tail, prefix_size, prefix, patch_at, patch_keep, patch, reappend, castagnoli = desc
    retained_size = wire_size - 4 - head - tail
    expected_output_size = retained_size + prefix_size + 4 * reappend
    status = OK
    if wire_size > capacity:
        status = TOO_LONG
    elif retained_size < 0 or prefix_size > prefix_limit or not 1 <= expected_output_size <= 65535:
        status = BAD_EDIT
    elif any((patch_keep >> index) & 1 and patch_at + index >= retained_size for index in range(4)):
        status = BAD_PATCH

    received = bytearray()
    for index, (value, keep, first, last) in enumerate(words):
        lanes = [lane for lane in range(width) if (keep >> lane) & 1]
        valid = (bool(lanes) and lanes == list(range(lanes[0], lanes[-1] + 1))
                 and first == (index == 0) and (first or lanes[0] == 0)
                 and (last or lanes[-1] == width - 1))
        received.extend((value >> (8 * lane)) & 0xff for lane in lanes)
        if status == OK:
            if not valid:
                status = FRAMING
            elif len(received) > min(capacity, 65535):
                status = TOO_LONG
    if status == OK and len(received) != wire_size:
        status = LENGTH

    edited = b""
    if status == OK:
        payload, got = received[:-4], received[-4:]
        if got != trailer(payload, castagnoli):
            status = BAD_FCS
        else:
            kept = payload[head:head + retained_size]
            for index in range(4):
                if (patch_keep >> index) & 1:
                    kept[patch_at + index] = (patch >> (8 * index)) & 0xff
            edited = prefix.to_bytes(prefix_limit, "little")[:prefix_size] + kept
            if reappend:
                edited += trailer(edited, castagnoli)
            assert len(edited) == expected_output_size
    return (tag, min(len(received), 65535), len(edited), status), edited


def build(directory, iw, ow, capacity, prefix_limit, seed, amount):
    rng = Random(seed)
    commands, outputs, reports = [], [], []

    def packet(payload, tag, *, lane=0, head=0, tail=0, prefix=b"", patch_at=0, mask=0,
               patch=0, reappend=False, castagnoli=False, wrong_crc=False, reverse=False,
               wire_size=None, fault=None):
        crc = trailer(payload, castagnoli ^ wrong_crc)
        wire = payload + (crc[::-1] if reverse else crc)
        if fault == "trailer":
            wire = wire[:-1] + bytes([wire[-1] ^ 2])
        if fault == "payload":
            wire = bytes([wire[0] ^ 0x20]) + wire[1:]
        if fault == "overrun":
            wire += bytes(capacity + 1 - len(wire))
        words = list(input_words(wire, iw, lane))
        if fault == "first":
            value, keep, first, last = words[0]
            words[0] = value, keep, not first, last
        if fault == "keep":
            value, keep, first, last = words[0]
            words[0] = value, 0, first, last
        descriptor = (tag, len(wire) if wire_size is None else wire_size, head, tail, len(prefix),
                      lane_word(prefix), patch_at, mask, patch, reappend, castagnoli)
        report, edited = scoreboard(descriptor, words, iw, capacity, prefix_limit)
        commands.append((*descriptor, len(words)))
        commands.extend(words)
        reports.append(report)
        for data, keep, first, last in input_words(edited, ow, 0):
            byte_mask = (1 << (8 * bin(keep).count("1"))) - 1
            outputs.append((data & byte_mask, keep, first, last, tag))
        return report, edited

    known = b"123456789"
    assert trailer(known, False).hex() == "2639f4cb"
    assert trailer(known, True).hex() == "839206e3"
    assert trailer(b"", True) == trailer(b"", False) == bytes(4)
    assert packet(known, 0x30, lane=iw-1, fault="trailer", reappend=True)[0][-1] == BAD_FCS
    report, edited = packet(known, 0x31, lane=iw-1, head=1, tail=1, prefix=b"X",
                            patch_at=1, mask=5, patch=0x00610042, reappend=True, castagnoli=True)
    assert report[-1] == OK and edited[:-4] == b"X2B4a678"
    assert packet(known, 0x32, lane=(iw-1)//2)[1] == known
    assert packet(known, 0x33, castagnoli=True, wrong_crc=True)[0][-1] == BAD_FCS
    assert packet(known, 0x34, reverse=True)[0][-1] == BAD_FCS
    packet(known, 0x35, castagnoli=True, fault="payload")
    packet(known, 0x36, wire_size=12)
    packet(known, 0x37, wire_size=14)
    packet(known, 0x38, fault="first")
    packet(known, 0x39, fault="keep")
    packet(known, 0x3a, wire_size=capacity+1)
    packet(known, 0x3b, wire_size=3)
    packet(known, 0x3c, patch_at=9, mask=1)
    packet(known, 0x3d, head=10)
    packet(b"", 0x3e, prefix=b"", reappend=True)
    packet(b"", 0x3f, prefix=b"E", reappend=True, castagnoli=True)
    packet(known, 0x40, wire_size=13, fault="overrun", castagnoli=True)
    packet(bytes(capacity-4), 0x41, lane=iw-1, castagnoli=True)
    packet(known, 0x32, reappend=True)
    packet(known, 0x32, castagnoli=True, reappend=True)

    for serial in range(amount):
        size = rng.randrange(capacity - 3)
        payload = rng.randbytes(size)
        head = rng.randrange(size + 1)
        tail = rng.randrange(size - head + 1)
        retain = size - head - tail
        prefix = rng.randbytes(rng.randrange(prefix_limit + 1))
        reappend = bool(rng.randrange(2))
        castagnoli = bool(rng.randrange(2))
        if not retain and not prefix and not reappend:
            reappend = True
        patch_at = rng.randrange(retain) if retain else 0
        mask = rng.randrange(1 << min(4, retain - patch_at))
        fault = (None, None, "trailer", "payload", "first", "overrun", "keep")[serial % 17 % 7]
        if serial % 4:
            fault = None
        packet(payload, rng.randrange(16), lane=rng.randrange(iw), head=head, tail=tail, prefix=prefix,
               patch_at=patch_at, mask=mask, patch=rng.getrandbits(32), reappend=reappend,
               castagnoli=castagnoli, wire_size=size+4, fault=fault)

    directory.mkdir(parents=True, exist_ok=True)
    rows_to(directory / "commands.txt", commands)
    rows_to(directory / "packets.txt", outputs)
    rows_to(directory / "reports.txt", reports)
    rows_to(directory / "totals.txt", [(len(outputs), len(reports))])


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--in-width", type=int, default=8)
    parser.add_argument("--out-width", type=int, default=5)
    parser.add_argument("--capacity", type=int, default=64)
    parser.add_argument("--prefix", type=int, default=8)
    parser.add_argument("--seed", type=int, default=10651)
    parser.add_argument("--frames", type=int, default=280)
    args = parser.parse_args()
    build(args.directory, args.in_width, args.out_width, args.capacity, args.prefix, args.seed, args.frames)


if __name__ == "__main__":
    main()
